# Security policy

## Reporting a vulnerability

Report it privately: open this repository's **Security** tab and choose
**Report a vulnerability**. Please don't open a public issue, pull request
or discussion for it.

Include what you can of:

- the component: the SDK, `debris-symbols`, DebrisServer, its deployment
  configs (`Server/deploy/`), or the wire contract (`Spec/`);
- the version, image tag or commit;
- how to reproduce it, and what an attacker gains.

You'll get an acknowledgement within a week, and updates as the fix
progresses. Once a fix ships we'll publish an advisory, crediting you
unless you'd rather we didn't.

## What counts

Debris makes privacy promises to the people whose devices report, so a
break in one of them is a vulnerability, even where nothing is "hacked".
For example:

- data leaving a device that the
  [Data Inventory](Sources/Debris/Debris.docc/DataInventory.md) says never
  does;
- a way to link install tokens across their 30-day epochs, or to tie a
  report to a person, a device or an IP address;
- DebrisServer storing or logging something it promises not to (a client
  IP, a wall-clock time, a field outside the wire schema);
- the ingest key, which ships in every app and is public by design, doing
  more than submitting reports for its own app.

[Server/THREAT-MODEL.md](Server/THREAT-MODEL.md) sets out what each
adversary should and shouldn't be able to do. A way past any line there is
in scope, as are the usual classes: authentication and session flaws in the
dashboard, injection, and denial of service beyond what the documented
quotas and limits allow.

Out of scope: the risks the threat model already accepts (its "Known
residual risks"), and findings that need an attacker already in control
of the end user's device or the developer's machine. A malicious or
compromised server operator is in scope: it is the threat model's first
adversary.

## Supported versions

Until 1.0, fixes land on `main` and ship in the next release; only the
latest release is supported. Upgrade the server first when a release
changes the wire schema (see [CHANGELOG.md](CHANGELOG.md)).
