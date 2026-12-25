# Deploy Debris on one server

This takes one new server to a working dashboard. It's the setup
[docs/scale.md](scale.md) recommends up to about 10,000 devices a day:
- the compose files in `Server/`, with Caddy in front for TLS;
- dashboard sign-in with GitHub accounts;
- backups encrypted and copied to S3-compatible storage.

Allow about an hour, most of it spent on accounts and DNS.

## What you need

- **A server**:
  - Ubuntu 24.04 LTS or later, with 2 CPUs, 4 GB of memory, 40 GB of disk and a public IPv4 address.
  - x86, because the server image is built for x86 only for now.
  - Any provider that accepts cloud-init "user data" makes step 1 a paste.
- **A hostname you'll keep.** It goes into every app build's
  `DebrisConfig.plist`, and builds people already have keep uploading to it
  for good. Moving to another provider later means a restore and a DNS
  change. Changing the hostname means waiting for old builds to die out.
- **A GitHub account** for each person who will open the dashboard.
- **S3-compatible storage** for the backups, such as Cloudflare R2 or Amazon S3.
- **GnuPG** on your own machine.

## 1. Create the server

Choose Ubuntu, add your SSH key, and give
[`Server/deploy/cloud-init.yaml`](../Server/deploy/cloud-init.yaml) as the
user data. To run a release, change `main` in it to the release's tag. On
first boot the server clones Debris into `/opt/debris` and runs
[`setup-host.sh`](../Server/deploy/setup-host.sh), which:

- installs Docker from Ubuntu, and Caddy from Caddy's repository, checking its signing key;
- turns on a firewall that lets in only SSH, HTTP and HTTPS. It also turns the firewall's log off, because that log records senders' addresses;
- turns off SSH passwords, once an SSH key is installed;
- turns on automatic security updates, for Docker and Caddy too, with a restart at 04:00 UTC when one needs it;
- writes `/opt/debris/Server/.env` with a database password and a sign-in secret generated, and every overlay below switched on.

It takes a few minutes; `cloud-init status --wait` on the server returns
when it's done. Without cloud-init, run the same as root:

```sh
git clone --depth 1 --branch main https://github.com/BenjaminBriggs/Debris.git /opt/debris
sh /opt/debris/Server/deploy/setup-host.sh
```

If your provider has a firewall of its own, open TCP 22, 80 and 443 and UDP
443.

The commands on the server below run as root. If your provider's image logs
you in as another user, such as `ubuntu`, start them with `sudo`, and copy
files to your home folder first, then `sudo mv` them into place.

## 2. Point the hostname at it

Add A and AAAA records for the hostname. If Cloudflare runs your DNS, set
the record to **DNS only**. Proxied, Cloudflare sees every phone's address
beside its report ([why](scale.md#flood-protection)).

## 3. Make a GitHub OAuth app

The dashboard signs in with OpenID Connect, and GitHub offers only OAuth for
people's accounts. [Dex](https://dexidp.io), in
[`docker-compose.dex.yml`](../Server/deploy/docker-compose.dex.yml), sits
between the two. It only says who someone is: Debris's access list still
decides who gets in.

In GitHub, open your account's **Settings ▸ Developer settings ▸ OAuth Apps
▸ New OAuth App**, or an organization's settings for an app the organization
owns. Set:

- Homepage URL: `https://<hostname>/dashboard`
- Authorization callback URL: `https://<hostname>/dex/callback`

Keep the client ID, and generate a client secret.

To let only members of one organization through, set `GITHUB_ORG` in step 6.
Each person then grants the app access to that organization at their first
sign-in. An organization that restricts OAuth apps has to approve it first,
under **Settings ▸ Third-party access**.

## 4. Make a key for the backups

On your own machine, not the server:

```sh
gpg --quick-gen-key 'Debris backups' default default never
fpr="$(gpg --list-keys --with-colons '=Debris backups' | awk -F: '/^fpr/ { print $10; exit }')"
gpg --armor --export "$fpr" > backup-recipient.asc
scp backup-recipient.asc root@<hostname>:/opt/debris/Server/deploy/
```

The fingerprint makes sure the file holds this key alone, not another key
whose name or address happens to match.

Dumps are encrypted to this key before they leave the server, so neither the
storage provider nor anyone holding the server's credentials can read them.
Keep the private key in two places, such as a password manager as well as
this machine. Without it nobody can read the backups, you included.

## 5. Make a bucket for the backups

Create a bucket with versioning off, and a key that can read, write and
delete objects in that bucket and nothing else. A deleted copy must be gone,
because dumps hold reports that the app has since deleted.

For Cloudflare R2, the token is **R2 ▸ Manage API tokens ▸ Object Read &
Write**, limited to the bucket. The endpoint is
`https://<account id>.r2.cloudflarestorage.com`. R2 deletes for real, and
clears out unfinished uploads after seven days.

Elsewhere, check two things. Some storage keeps deleted objects unless a
rule says otherwise (Backblaze B2 does, until its lifecycle rule keeps only
the latest version). And set a rule that clears out unfinished multipart
uploads after a few days. For Amazon S3, also set `OFFSITE_S3_PROVIDER=AWS`
and `OFFSITE_S3_REGION` to the bucket's region.

## 6. Fill in `.env`

In `/opt/debris/Server/.env`:

```sh
PUBLIC_BASE_URL=https://debris.example.com
OIDC_ISSUER=https://debris.example.com/dex
GITHUB_CLIENT_ID=…
GITHUB_CLIENT_SECRET=…
# Optional: only this organization's members.
GITHUB_ORG=
# The address each person's GitHub profile shows publicly, or the account's
# primary address if the profile shows none.
DASHBOARD_ALLOWED_EMAILS=you@example.com
OFFSITE_PATH=debris-backups
OFFSITE_S3_ENDPOINT=https://<account id>.r2.cloudflarestorage.com
OFFSITE_S3_PROVIDER=Cloudflare
OFFSITE_S3_ACCESS_KEY_ID=…
OFFSITE_S3_SECRET_ACCESS_KEY=…
```

`DEBRIS_IMAGE_TAG` already names the image built from the commit you cloned.
CI publishes it a few minutes after a commit reaches `main`.

## 7. Start it

```sh
cd /opt/debris/Server
sed 's/debris.example.com/<hostname>/' deploy/Caddyfile > /etc/caddy/Caddyfile
systemctl reload caddy
docker compose up -d
docker compose ps
curl -fsS https://<hostname>/api/v1/ready
```

Caddy gets its certificate on the first request, once the DNS from step 2
has spread. `COMPOSE_FILE` in `.env` lists the overlays, so `docker compose`
needs no `-f` here.

## 8. Sign in and register your apps

Open `https://<hostname>/dashboard` and sign in with GitHub. Then:
- register each app under **Apps ▸ Register an app**, and download its
  `DebrisConfig.plist`, which is shown once;
- for symbols from CI, see [Symbolication](symbolication.md).

## 9. Watch it

- Point an uptime service at `https://<hostname>/api/v1/ready`, and alert
  when the disk passes 80%.
- In the first week, `docker compose logs backup offsite` should show one
  dump a day and its copy.
- Restore once (below) before you need to.

## Upgrades

These update themselves: Ubuntu's security fixes (Docker's included), Caddy,
and the restart some updates need. Debris doesn't. Read the
[changelog](../CHANGELOG.md), then:

```sh
cd /opt/debris
git fetch --depth 1 origin tag v1.1.0 && git checkout v1.1.0
# Set DEBRIS_IMAGE_TAG=v1.1.0 in Server/.env
cd Server && docker compose up -d
```

If the release changed `deploy/Caddyfile`, copy it to `/etc/caddy` again as
in step 7.

## Restore from the off-site copy

Start from an empty database, as [README ▸ Backups](../Server/README.md#backups)
explains. Decrypt on your own machine and stream the dump in over SSH, so no
unencrypted copy is written anywhere:

```sh
# On your machine: download a dump from the bucket (with rclone or the
# provider's console), then:
ssh root@<hostname> 'cd /opt/debris/Server && docker compose stop app backup offsite &&
    docker compose exec -T postgres dropdb -U debris --force debris &&
    docker compose exec -T postgres createdb -U debris debris'
gpg -d debris-2026-12-18.dump.gpg | ssh root@<hostname> \
    'cd /opt/debris/Server && docker compose exec -T postgres pg_restore -U debris -d debris --no-owner'
ssh root@<hostname> 'cd /opt/debris/Server && docker compose start app backup offsite'
```

Backups stop while the restore runs, so a half-restored database is never
dumped and copied. The copies in the bucket are thinned the way the dumps on
the server are, over the dumps in both places together
([`offsite.sh`](../Server/deploy/offsite.sh) has the rules), and a copy is
never replaced. A rebuilt server, or one rolled back to an older snapshot,
doesn't delete copies for being newer than its own dumps.
