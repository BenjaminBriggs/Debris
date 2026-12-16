#!/usr/bin/env python3
"""Checks that Spec/ is consistent with itself.

- openapi.yaml is a valid OpenAPI 3.1 document.
- fixtures/manifest.json lists every fixture file, once.
- Each fixture validates against its operation's request schema exactly
  when the manifest's `matchesSchema` says it does.
- Each valid fixture uses only fields the schema documents, and is listed
  among its operation's examples.
- Each status the manifest expects is one its operation documents, and
  each expected response body, first time and on replay, matches that
  response's schema and uses only fields it documents.

It does not check that a server behaves this way; that is the job of the
conformance tests, which post these fixtures to a running backend.

    python3 -m pip install --require-hashes -r Spec/tools/requirements.txt
    python3 Spec/tools/check.py
"""

from __future__ import annotations

import copy
import json
import sys
from pathlib import Path

import yaml
from jsonschema import Draft202012Validator, FormatChecker
from openapi_spec_validator import validate as validate_openapi
from referencing import Registry, Resource
from referencing.jsonschema import DRAFT202012

SPEC_DIR = Path(__file__).resolve().parent.parent
OPENAPI = SPEC_DIR / "openapi.yaml"
FIXTURES = SPEC_DIR / "fixtures"
MANIFEST = FIXTURES / "manifest.json"
BASE_URI = "urn:debris:openapi"
HTTP_METHODS = {"get", "put", "post", "delete", "options", "head", "patch", "trace"}


class Problems:
    def __init__(self) -> None:
        self.items: list[str] = []

    def add(self, where: str, message: str) -> None:
        self.items.append(f"{where}: {message}")


def strict(document: dict) -> dict:
    """A copy of the document in which every object schema with
    `properties` and no `additionalProperties` refuses anything else, so a
    field the SDK sends but the schema never mentions shows up."""
    document = copy.deepcopy(document)

    def walk(node: object) -> None:
        if isinstance(node, dict):
            if (
                isinstance(node.get("properties"), dict)
                and "additionalProperties" not in node
                and "unevaluatedProperties" not in node
            ):
                node["unevaluatedProperties"] = False
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)

    walk(document["components"])
    return document


def validator_factory(document: dict):
    """Validators for `#/...` pointers into `document`, which keeps its
    internal `$ref`s working."""
    registry = Registry().with_resource(
        BASE_URI, Resource.from_contents(document, default_specification=DRAFT202012)
    )
    checker = FormatChecker()
    for name in ("date-time", "uuid"):
        if name not in checker.checkers:
            sys.exit(f"jsonschema can't check format '{name}': install Spec/tools/requirements.txt")

    def make(pointer: str) -> Draft202012Validator:
        return Draft202012Validator(
            {"$ref": f"{BASE_URI}{pointer}"}, registry=registry, format_checker=checker
        )

    return make


def resolve(document: dict, node: dict) -> dict:
    """Follows a local `$ref` (as in `responses`) to its target."""
    while "$ref" in node:
        target: object = document
        for part in node["$ref"].removeprefix("#/").split("/"):
            target = target[part]  # type: ignore[index]
        node = target  # type: ignore[assignment]
    return node


def documented(responses: dict, status: int) -> str | None:
    """The key in `responses` that covers `status`, if any."""
    if str(status) in responses:
        return str(status)
    ranged = f"{status // 100}XX"
    if ranged in responses:
        return ranged
    return None


def no_duplicate_keys(pairs: list[tuple[str, object]]) -> dict:
    keys = [key for key, _ in pairs]
    duplicates = sorted({key for key in keys if keys.count(key) > 1})
    if duplicates:
        raise ValueError(f"duplicate keys {duplicates}")
    return dict(pairs)


def first_error(validator: Draft202012Validator, instance: object) -> str | None:
    errors = sorted(validator.iter_errors(instance), key=lambda e: list(e.absolute_path))
    if not errors:
        return None
    error = errors[0]
    path = "/".join(str(part) for part in error.absolute_path) or "(root)"
    more = f" (and {len(errors) - 1} more)" if len(errors) > 1 else ""
    return f"{path}: {error.message[:200]}{more}"


def main() -> int:
    problems = Problems()

    document = yaml.safe_load(OPENAPI.read_text(encoding="utf-8"))
    try:
        validate_openapi(document)
    except Exception as error:  # noqa: BLE001 - report whatever the validator raises
        problems.add("openapi.yaml", f"not a valid OpenAPI document: {error}")
        print("\n".join(problems.items))
        return 1

    schema_for = validator_factory(document)
    strict_schema_for = validator_factory(strict(document))
    manifest = json.loads(MANIFEST.read_text(encoding="utf-8"))
    entries = manifest["fixtures"]

    # The manifest and the files agree.
    listed = [entry["file"] for entry in entries]
    on_disk = sorted(
        path.relative_to(FIXTURES).as_posix()
        for path in FIXTURES.rglob("*.json")
        if path != MANIFEST
    )
    for file in sorted({file for file in listed if listed.count(file) > 1}):
        problems.add(file, "listed more than once in manifest.json")
    for file in sorted(set(on_disk) - set(listed)):
        problems.add(file, "not listed in manifest.json")
    for file in sorted(set(listed) - set(on_disk)):
        problems.add(file, "listed in manifest.json but missing")

    examples: dict[tuple[str, str], set[str]] = {}
    for path, item in document["paths"].items():
        for method, operation in item.items():
            if method not in HTTP_METHODS:  # a path's summary, parameters, servers...
                continue
            content = operation.get("requestBody", {}).get("content", {}).get("application/json", {})
            examples[(method, path)] = {
                example["externalValue"].removeprefix("fixtures/")
                for example in content.get("examples", {}).values()
                if "externalValue" in example
            }

    checked = 0
    for entry in entries:
        file = entry["file"]
        if file not in on_disk:
            continue
        method, path = entry["request"].split(" ", 1)
        method = method.lower()
        operation = document["paths"].get(path, {}).get(method)
        if operation is None:
            problems.add(file, f"no operation {entry['request']} in openapi.yaml")
            continue

        status = entry["status"]
        response_key = documented(operation["responses"], status)
        if response_key is None:
            problems.add(file, f"{entry['request']} documents no {status} response")

        pointer = operation["requestBody"]["content"]["application/json"]["schema"]["$ref"]
        raw = (FIXTURES / file).read_text(encoding="utf-8")
        try:
            body = json.loads(raw, object_pairs_hook=no_duplicate_keys)
        except ValueError as error:
            body, parse_error = None, str(error)
        else:
            parse_error = None

        if body is None:
            if entry["matchesSchema"]:
                problems.add(file, f"manifest says it matches the schema, but it isn't JSON: {parse_error}")
        else:
            error = first_error(schema_for(pointer), body)
            if entry["matchesSchema"] and error:
                problems.add(file, f"should match {pointer} but doesn't: {error}")
            if not entry["matchesSchema"] and not error:
                problems.add(file, f"should not match {pointer}, but does")

        if 200 <= status < 300:
            if body is not None and not error:
                undocumented = first_error(strict_schema_for(pointer), body)
                if undocumented:
                    problems.add(file, f"sends a field the schema doesn't document: {undocumented}")
            if file not in examples[(method, path)]:
                problems.add(file, f"not among the examples of {entry['request']}")
            for key in ("response", "replay"):
                if key not in entry:
                    problems.add(file, f"a 2xx fixture needs the expected '{key}'")
                elif response_key is not None:
                    response = resolve(document, operation["responses"][response_key])
                    response_schema = response["content"]["application/json"]["schema"]["$ref"]
                    # Strict, like a valid request: an answer field the
                    # schema doesn't document fails, so the conformance tests
                    # (server == manifest) also hold the schema to the server.
                    error = first_error(strict_schema_for(response_schema), entry[key])
                    if error:
                        problems.add(file, f"'{key}' doesn't match {response_schema}: {error}")
        else:
            for key in ("response", "replay"):
                if key in entry:
                    problems.add(file, f"only 2xx fixtures carry a '{key}'")
        checked += 1

    # Every example is a fixture that the manifest expects to succeed.
    succeeding = {
        (entry["request"].split(" ", 1)[0].lower(), entry["request"].split(" ", 1)[1], entry["file"])
        for entry in entries
        if 200 <= entry["status"] < 300
    }
    for (method, path), files in examples.items():
        for file in sorted(files):
            if (method, path, file) not in succeeding:
                problems.add(file, f"an example of {method.upper()} {path}, but not a 2xx fixture for it")

    if problems.items:
        print(f"{len(problems.items)} problem(s):")
        print("\n".join(f"  {item}" for item in problems.items))
        return 1
    print(f"openapi.yaml is valid; {checked} fixtures agree with it and with manifest.json.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
