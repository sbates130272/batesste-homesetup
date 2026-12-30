# batesste-homesetup

A repository of tools and applications I use to maintain my home IT
infrastructure.

# dyndns

The [dyndns](./dyndns) folder contains a simple bash script that I use
in combination with an [AWS S3][ref-aws-s3] object to track the IP
address of my home router. I can use this to connect to my main home
server while I am travelling. From there I can jump to any other
machine in the system. See [the README.md](./dyndns/README.md) for
more information.

# Homebridge

The [homebridge](./homebridge) folder version-controls the
[Homebridge][ref-homebridge] setup on `snoc-beelink`, which lets
[Apple HomeKit][ref-homekit] talk to all my home automation devices —
Eufy cameras, Govee leak sensors, Wemo outlets, Emporia energy monitors and
per-person presence.

It is an apt install from `repo.homebridge.io`, not the docker one an
earlier version of this README described. `deploy.sh` re-asserts the
parts this repo owns: the Config UI on loopback, the `tailscale serve`
listener that publishes it to the tailnet on `:8581`, and the absence
of a public Funnel in front of it. `sync-config.sh` captures the live
config back into the repo with every credential redacted. See [the
README.md](./homebridge/README.md) for more information.

# Home Assistant

The [home-assistant](./home-assistant) folder runs
[Home Assistant][ref-home-assistant] in a container alongside
Homebridge, tracks presence through the Companion app rather than
importing the Homebridge accessories over HomeKit — a route the
already-paired bridges close — and exposes what it has to the
[Hermes](./hermes) agent over MCP. See [the
README.md](./home-assistant/README.md) for more information.

# House

The [house](./house) folder names the rooms and devices of the house
once, in `inventory.yaml`, and generates or pushes the copies the other
folders need: the Emporia plug labels for Prometheus and Homebridge,
and the floors, areas and plug sensors in Home Assistant. The inventory
is encrypted with git-crypt, as are who lives here and the photographs
of the rooms; the code and a made-up house for the tests are not. See
[the README.md](./house/README.md) for what it reaches and what still
has to be done by hand in the Apple Home app.

# SSL Certificate

Note that this is no longer in use. Remote access to the homelab now
goes through [Tailscale][ref-tailscale], which terminates TLS itself
with a certificate it manages, so there is nothing to renew by hand.
The `homelab.raithlin.com` vhosts have been removed from the nginx
configuration — see [the nginx README.md](./nginx/README.md). The
steps below are kept for reference in case a public hostname is ever
wanted again.

In order to connect to http-based services inside my home setup I want
to deploy [SSL certificates][ref-ssl-certs] that have been
authenticated. There is an easy command line way to do this based on
[this tutorial][ref-ssl-tutorial] that uses
[certbot][ref-certbot]. This tutorial is so good I won't both
repeating the steps here. Just refer to it and you should be good,
though you do want to make sure you run the command for my homelab
domain:
```
$ sudo certbot certonly --manual --preferred-challenges dns -d "*.homelab.raithlin.com"
```

Note that we do need to create a TXT based DNS record on my domain
manager who is currently [GoDaddy][ref-godaddy].

# Grafana and Prometheus

These are used for monitoring my home network and, in time, other
things. Grafana is installed from their apt repository and Prometheus
is installed from the Ubuntu repository.

## Grafana Configuration

The Grafana configuration is version-controlled in the
[grafana](./grafana) folder. Dashboard JSON files and
provisioning YAML are deployed to the live Grafana instance
via a deploy script. Dashboards can also be exported back
from the Grafana UI into the repo for round-trip editing.
See [the README.md](./grafana/README.md) for more
information.

However it is worth noting that on systems with WiFi we do want to
enable the WiFi collector. We can do this by adding the following to
an override file.
```
[Service]
ExecStart=
ExecStart=/usr/bin/prometheus-node-exporter $ARGS --collector.wifi
```
Note that unfortunately this collector is not available for macOS and
so this won't work on Mac-based systems. Do not add the flag there
anyway: it is not compiled into the `darwin` build, so node-exporter
exits on the unknown flag rather than ignoring it. `snoc-shannon` is
covered instead by the `mac-wifi.sh` textfile collector, installed by
[`deploy-agent-darwin.sh`](./prometheus/textfile-collectors/deploy-agent-darwin.sh);
see [the prometheus README.md](./prometheus/README.md) for what it
reads and why it reads it that way.

Note that in order to gather more data we alter the retention default
policy in Prometheus. In Ubuntu we do this via adding the following to
the ```/etc/default/prometheus``` file and then restart the Prometheus
systemd service.
```
# Set the command-line arguments to pass to the server.
# Due to shell escaping, to pass backslashes for regexes, you need to double
# them (\\d for \d). If running under systemd, you need to double them again
# (\\\\d to mean \d), and escape newlines too.
ARGS="--storage.tsdb.retention.size=10GB"
```

## Prometheus Configuration

The Prometheus configuration is version-controlled in the
[prometheus](./prometheus) folder. Scrape targets are managed via
[file_sd_configs][ref-file-sd] so that adding or removing a target
does not require editing the main `prometheus.yml` file. Prometheus
watches the target JSON files and picks up changes automatically.

### Adding a new target

Use the helper script to add a target to an existing job:
```bash
cd prometheus
./add-target.sh node 10.0.0.50:9100 server_name=snoc-newbox
```
This appends to the appropriate `targets/<job>.json` file. To also
deploy the updated file to the live Prometheus instance add the
`--deploy` flag:
```bash
./add-target.sh --deploy node 10.0.0.50:9100 \
    server_name=snoc-newbox
```

### Deploying configuration changes

To deploy both `prometheus.yml` and all target files:
```bash
cd prometheus
./deploy.sh
```
The script validates the config with `promtool` before copying
anything. Use `--targets-only` to deploy only target files (no
Prometheus reload needed). Use `--dry-run` to preview without
making changes.

### Target files

Each scrape job has a corresponding JSON file in `targets/`:

| File                             | Job                       |
| -------------------------------- | ------------------------- |
| `prometheus.json`                | prometheus                |
| `node.json`                      | node                      |
| `emporia.json`                   | emporia                   |
| `speedtest_probe.json`           | speedtest_probe           |
| `speedtest_exporter.json`        | speedtest_exporter        |
| `icloud.json`                    | icloud                    |
| `amd-gpu-metrics-exporter.json`  | amd-gpu-metrics-exporter  |
| `rdma-exporter.json`             | rdma-exporter             |
| `nvme-exporter.json`             | nvme-exporter             |
| `openai_exporter.json`           | openai_exporter           |
| `cursor-exporter.json`           | cursor-exporter           |
| `gh-actions-exporter.json`       | gh-actions-exporter       |
| `lemonade-exporter.json`         | lemonade-exporter         |
| `loki.json`                      | loki                      |
| `alloy.json`                     | alloy                     |

### Emporia smartplug labels

The smartplugs are scraped from [emvue-exporter][ref-emvue], which
runs on the home server and is its own repository. What is specific to
this house is the plug names, so those live here in
`prometheus/emvue-exporter/labels.json` and are installed with:
```bash
cd prometheus/emvue-exporter
./deploy.sh
```
The Emporia SmartPlugs dashboard names every plug from that file. The
file is generated from [`house/inventory.yaml`](./house/inventory.yaml),
so renaming a plug or adding one is a change there, followed by
`house/render.py`.

Every scrape target is listed by hand in
`prometheus/targets/<job>.json`. An [Avahi][ref-avahi] mDNS
auto-discovery path used to sit alongside that and was retired
on 6 October 2026, having never actually run on any host — see
the [prometheus README.md](./prometheus/README.md) for what it
was and what reviving it would take.

# Loki

Prometheus and Grafana cover metrics; [Loki](./loki) covers
logs. It runs on the home server and every Linux box in the fleet
ships its systemd journal there with [Grafana Alloy][ref-alloy], so
"why did that exporter die" is a Grafana query rather than an ssh
session on whichever machine is suspect.

Both packages come from the Grafana apt repository that Grafana
itself already uses. Retention is 90 days, and `/var/lib/loki` is
its own logical volume because Loki caps retention by time and has
no size limit — the volume boundary is the only thing standing
between a runaway log source and a full root filesystem. See [the
README.md](./loki/README.md) for the config, the agent rollout, and
the handful of ways Alloy fails without saying anything.

# journald

The flip side of shipping every journal to Loki is that the local
journal on each box only needs to be a buffer, not an archive — and
on `snoc-beelink` it was not treated as one. [journald](./journald)
caps it.

With no `SystemMaxUse=` set, journald grows to 10% of its filesystem
and stops. That default assumes `/var` is its own volume; here the
journal shares a 98 GiB LV with `/home` and `/var/lib/docker`, so the
ceiling was a 9.8 GiB claim nobody had chosen, on space other things
needed more. It had reached 3.9 GiB by the time anyone looked. The cap is 1
GiB — about three weeks — because anything older is a Loki query. See
[the README.md](./journald/README.md) for why the drop-in filename is
load-bearing, and why `journalctl --disk-usage` is not a test that it
worked.

# Container registry

The [zot](./zot) folder runs a container registry on `snoc-strix`, so
the fleet pulls images from the LAN rather than reaching out to Docker
Hub once per node per image. My `batesste-ansible` project points the
nodes at it.

[Harbor][ref-harbor] was the obvious candidate and turned out not to
be installable the way I wanted it: it ships only as a stack of
containers, with no package or binary release of any of its seven
services. [zot][ref-zot] is a single static Go binary under systemd —
no container runtime underneath the thing that stores the containers,
which matters the first time the registry is what brings a node up —
and it still has the web UI, the access control, the mirroring and the
optional Trivy scanning that made Harbor attractive.

It serves plain HTTP on `:8080` to the LAN, which means every client
has to name it in `insecure-registries` before Docker will speak to
it, and it means credentials cross the LAN in clear. Anonymous pulls
are allowed and pushes are not, so only the build account needs a
password at all. See [the README.md](./zot/README.md) for the client
configuration, the account layout, and the handful of things that fail
with a bare 401 and no explanation.

# nginx

The [nginx](./nginx) folder holds the reverse proxy configuration for
the home server. nginx publishes a few container UIs on their own LAN
ports and provides the loopback mux that [Tailscale][ref-tailscale]
Funnel points at. Configuration is deployed with a script that
validates the whole tree with `nginx -t` before touching `/etc/nginx`.

Which address a `listen` directive binds is what separates LAN traffic
from Tailscale traffic — the unauthenticated Prometheus vhost is bound
to the LAN address only, while the basic-auth one sits on loopback for
`tailscale serve` to proxy to. These must not be collapsed into
wildcard binds.

That does mean nginx binds an address belonging to the WiFi interface,
which is not present that early in boot, so nginx used to lose the race
and die with `bind() to 10.0.0.15:80 failed (99: Cannot assign
requested address)`. `network-online.target` does not help here because
nothing on this machine gates it. The fix is
`net.ipv4.ip_nonlocal_bind=1`. See [the README.md](./nginx/README.md)
for the full analysis and the deploy instructions.

# Hermes

The [hermes](./hermes) folder covers the Hermes agent running on the
home server. It runs as a pair of *user* systemd units rather than
system ones, which matters because `Linger` has to be enabled for the
account or nothing starts at boot.

Every token it generates comes from the Lemonade server on `snoc-strix`
over the tailnet — no cloud inference in the hot path. That server keeps
three models resident at a time, so the routing table is built to name
exactly three: a 35B MoE with speculative decoding as the main agent, a
coder model for subagents and as the fallback, and a 4B for the short
side-calls like titles and triage. Speech-to-text runs on the same GPU;
it lands in a separate slot category and so costs none of the three.

Hermes owns its own install directory and rewrites its config on every
update, so the folder does not template that config — it holds the
decisions that would otherwise be lost (the model routing, the MCP
servers, the gateway's listeners and plugins, the skills each agent
needs, the credential sync, the health checks) and a `deploy.sh` that
re-asserts them idempotently.

The Lemonade API key lives in three places and all three have to agree.
When they drifted, every model call returned `HTTP 401` and every
scheduled job failed quietly into Telegram for twelve days; the sync
script and the health check both exist to make that loud.

The agent can also drive a GUI. The server is headless, so Hermes gives
the bot its own Xfce screen on the host (the Bot Screen), which Hermex
and the dashboard stream live and let a person take over.
[hermes/computer-use.yaml](./hermes/computer-use.yaml) holds the
settings; the container this repo used to build for the job is gone.

See [the README.md](./hermes/README.md) for the model evidence, the
rotation runbook, and the two historical fixes — the dashboard port
collision and the duplicate system unit that had restarted 140,989
times.

# Dograh

The [dograh](./dograh) folder runs [Dograh][ref-dograh], a self-hosted
voice-agent platform, as a Docker Compose stack on the home server.
It gives a browser on the tailnet a spoken conversation, and through a
small bridge (`hermes-voice-bridge.py`) that conversation is with
Hermes: the agent on the call passes what was said to the bridge, the
bridge asks Hermes' default agent, and the answer is read out. Each
call is a Hermes session of its own, which the bridge titles
`Voice call, Dec 22 11:05:03` once the first answer is in; what a smoke
test or `--test-tools` leaves behind is titled `Voice line test, ...`
and archived, so it is not in the chat list. The
voice line is at `https://dograh.fold-leaffish.ts.net/`, which sends
the browser on to a page with one button, Call Hermes. That page is
made for a phone: the Dograh editor is wider than a phone's screen
and has no address that opens onto a call. It places the call as
whoever is signed in to Dograh in that browser, and shows Sign in when
nobody is. Phone calls placed by Hermes through the Hermes Talk plugin
come after that, and need a carrier and a number.

A voice call reaches Hermes with the tools it has in chat, the shell
and file edits included, and nobody there to approve anything, by
choice. Hermes runs a flagged command if its permanent approvals list
covers it and refuses any other; its code-execution tool stays refused
on a turn nobody attends unless `approvals.unattended_mode` is changed.
The bridge's header says what else stands between a misheard sentence
and a shell, and where to tighten it.

The vendor's compose file is kept as upstream ships it, bar two
scanner marks, and the local decisions are in an override beside it.
The database and cache are not published at all; the three ports a
browser needs bind to loopback and reach the tailnet through
`tailscale serve` under the stack's own name,
`dograh.fold-leaffish.ts.net`, which is also what gives the browser the
HTTPS origin a microphone requires. Run the stack through `deploy.sh`,
which also sets the image registry: it re-asserts the stack, those
serve entries and the plugin's endpoint settings, and finishes by
checking the path a browser actually takes. It installs the bridge as
a user unit once the bridge has its token and Hermes has an API key;
the Dograh side of the bridge (a credential, two tools and the
workflow) is `hermes-voice-provision.py`, run by hand with a Dograh API
key. That script also writes the one page behind the short address
and the small file that tells the call page which agent to call;
`deploy.sh` installs the call page (`voice-line/call.html`), and
another small unit hands all three out. The call page is served on the
same port as the UI, at `/hermes-line/`, because only a page at that
address can use the Dograh sign-in; it holds no secret. Signing in is
not the only way to place a call: a Dograh API key of the same
workspace does it too, and the provisioning script's key is in a file
on the server. The page follows five interfaces of Dograh
(`/api/auth/oss`, `/api/config/version`, the request that creates a
run, `/turn/credentials` and the messages on the call's socket), so
try a call from it after every Dograh upgrade. The agent's page in the editor,
`https://dograh.fold-leaffish.ts.net:3010/workflow/2`, stays as the
fallback. A browser that is not on the tailnet and reaches the stack
through SSH forwards needs one more forward,
`-L 3478:127.0.0.1:3478`, for a call's audio: a relay in the stack
takes it over TCP there. Such a browser opens the call page by its own
address, `https://dograh.fold-leaffish.ts.net:3010/hermes-line/`,
through its forward of port 3010: the short address is on port 443,
which those forwards do not carry. The two phone units are installed
only once the plugin's secrets are entered and
`hermes talk phone setup` has switched Phone mode on.

The stack's secrets are kept in the dotfiles, as the credentials Hermes
reads are. There are seven: five in `dograh/.env` (the login-signing
secret, the passwords of the database, the cache and the object store,
and the relay's secret) and two in the bridge's own file (its token and
the Dograh API key).
`dograh/sync-secrets.sh` keeps the two files on the box in step with
`~/.secrets.env`, where each has a name beginning `DOGRAH_`, and
`deploy.sh` runs it first and checks it last. A rebuilt box is given
the values the old one had, so a restored database still opens. One
rule differs from the Hermes side: a value on the box is never replaced
by a different one from the dotfiles. Some of these are bound to stored
data (a database volume keeps the password it was first started with),
so where the two differ the deploy stops and says which side to
believe. The first copy into the dotfiles is one command, run by hand:
`./sync-secrets.sh --to-dotfiles`. A box with no dotfiles deploys with
`--skip-secrets`.

# Firefly III

I use [Firefly III][ref-firefly] for personal finance tracking. I have
a [GitHub repo][ref-batesste-ff] dedicated to this. Best refer to that
repo for more information.

# Home Internet Speedtest

In order to ensure my WAN connection is stable I run a speedtest using
[this container][ref-speedtest] and then integrate the metrics into my
Prometheus and Grafana servers. Using something like this:
```
docker run -d --restart=always \
  -p 9469:9469 \
  billimek/prometheus-speedtest-exporter:latest
```
See the referenced project for an example of the Prometheus scrape
config and the Grafana dashboard.

# Backups

We enable backups of homelab data to AWS S3 buckets. See the
[backup README.md](./backup/README.md) for details:

- **Disk images** — [mountpoint-s3][ref-mountpoint] and a system
  systemd timer (`batesste-s3-backup`, daily).
- **Hermes agent** — `hermes backup` plus AWS CLI upload
  (`batesste-hermes-s3-backup`, weekly user timer).
- **Docker volumes** — [offen/docker-volume-backup][ref-dvb] for
  Firefly III and Time Machine (see project compose files).

# Time Machine

In order to backup my MacBook we use [this timemachine
repo][ref-time-machine] on the home server. In order to get this
started and in order to provide AWS S3 backup of the volume that
contains the time machine data use the [docker
compose](./time-machine/batesste-time-machine.dc.yml) file.

Place a ```.aws.creds.env``` file in the ```time-machine``` folder of
the form:
```bash
AWS_ACCESS_KEY_ID="<my AWS id>"
AWS_SECRET_ACCESS_KEY="<my AWS secret>
```
Then install using something like (only once ever):
```bash
cd time-machine
docker volume create batesste-time-machine
docker compose -f batesste-time-machine.dc.yml -d up
```
Note that since we are not broadcasting you will need to establish a
link to the server via the instructions in main repo.

[ref-aws-s3]: https://aws.amazon.com/s3/
[ref-homebridge]: https://homebridge.io/
[ref-ssl-certs]: https://www.kaspersky.com/resource-center/definitions/what-is-a-ssl-certificate
[ref-ssl-tutorial]: https://ongkhaiwei.medium.com/generate-lets-encrypt-certificate-with-dns-challenge-and-namecheap-e5999a040708
[ref-certbot]: https://eff-certbot.readthedocs.io/en/latest/index.html
[ref-godaddy]: https://godaddy.com/
[ref-firefly]: https://docs.firefly-iii.org/
[ref-batesste-ff]:https://github.com/sbates130272/batesste-firefly-iii
[ref-speedtest]:https://github.com/billimek/prometheus-speedtest-exporter
[ref-emvue]: https://github.com/sbates130272/emvue-exporter
[ref-mountpoint]: https://github.com/awslabs/mountpoint-s3
[ref-dvb]: https://github.com/offen/docker-volume-backup
[ref-time-machine]: https://github.com/mbentley/docker-timemachine
[ref-file-sd]: https://prometheus.io/docs/prometheus/latest/configuration/configuration/#file_sd_config
[ref-home-assistant]: https://www.home-assistant.io/
[ref-homekit]: https://www.apple.com/home-app/
[ref-avahi]: https://avahi.org/
[ref-alloy]: https://grafana.com/docs/alloy/latest/
[ref-tailscale]: https://tailscale.com/
[ref-harbor]: https://goharbor.io/
[ref-dograh]: https://docs.dograh.com/
[ref-zot]: https://zotregistry.dev/
