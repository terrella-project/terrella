# Runbook — moving the stack's home from earth to neptune

> **Status: moved on 2026-12-02** (#143). Part 1 was run on neptune as it is written here,
> and part 2 the same afternoon, between 12:28 and 12:32 local time. What each found is marked
> **Found**. Of part 3, the call from another machine and the unattended job are done; earth
> put to sleep and the ledger's backup on its new home are still to do.

The stack's home is the machine that runs the gateway (LiteLLM), the ledger and the chat
data (Postgres), the chat page (Open WebUI) and the dashboards (Grafana, Prometheus). Until
2026-12-02 that was earth, which sleeps and boots into Windows. neptune is always on, so the
home moved there and earth stays what it is good at: a fast serving machine
([ADR-0010](../adr/ADR-0010-neptune-future-primary-node.md)).

| | Before | After |
|---|---|---|
| Gateway, ledger, chat page, dashboards | earth | neptune |
| earth's ollama and its models | earth | earth, reached from neptune over the tailnet |
| neptune's ollama | neptune, reached from earth | neptune, reached through the host gateway |
| A `local/` role when earth sleeps | nothing runs at all | the role is away, everything else is served |

The same tree installs on both machines: [stack/quadlet](../../stack/quadlet/README.md#one-tree-several-machines)
says how the install is told which machine it is on and which role it has.

## What neptune needs first

None of this is in this repo; it belongs to the machine's own provisioning.

- **The login user lingers** (`loginctl enable-linger`), or the stack stops when the last
  session ends.
- **Port 9090 is free.** Fedora Server's Cockpit listens there, and Prometheus publishes
  `127.0.0.1:9090`.
- **Room.** The stack on earth holds about 2 GB of memory (the gateway 1 GB, the chat page
  0.75 GB). On disk: the ledger 220 MB, the chat page's volume 1.1 GB, eight images.
- **Rootless podman**, as on earth, and SELinux enforcing: the units are written for both.
- **`tailscale serve` may be run by the login user** (`tailscale set --operator=<user>`).
- **neptune reaches earth's ollama by a name only the tailnet answers.** From neptune the
  bare name `earth` was answered by two resolvers, and one of them gave an address earth no
  longer holds. Give the full tailnet name in neptune's `stack/.env`, as shown below, and
  check it: `curl -s http://earth.<tailnet>:11434/api/version`.
- **A clone of this repo** at `~/src/terrella-project/terrella`, which nothing updates by
  itself. Before an install it is moved, by hand, to the commit that is to be installed, so
  that what runs on the home is a commit one can name:

```bash
# on neptune
cd ~/src/terrella-project/terrella
git fetch origin && git checkout --detach origin/main
git log -1 --format='%h %s'
```

## Part 1 — the rehearsal

The whole stack on neptune with an empty ledger, throwaway secrets and a throwaway key,
served to nothing. earth is not touched. It proves the install, the three kinds of route and
the dashboards before any data moves.

```bash
# on neptune
cd ~/src/terrella-project/terrella
stack/scripts/generate-env.sh        # throwaway secrets. Never on a machine that has a ledger.
echo 'OLLAMA_URL_EARTH=http://earth.<tailnet>:11434' >> stack/.env
```

One provider key, so that a cloud model can be tried. It is copied from earth without being
shown:

```bash
# on earth
grep '^ANTHROPIC_API_KEY=' ~/src/terrella-project/terrella/stack/.env \
  | ssh neptune 'cd ~/src/terrella-project/terrella/stack \
      && { grep -v "^ANTHROPIC_API_KEY=" .env; cat; } > .env.new \
      && install -m 600 .env.new .env && rm .env.new'
```

Install and start. The machine is taken from the host name, so no argument is needed. The
chat page keeps its data in a database of its own, which a new home does not have: it is
made once, after Postgres is up and before the rest starts.

```bash
# on neptune
stack/quadlet/install.sh             # says "machine neptune, role home"
systemctl --user start terrella-postgres.service
podman exec terrella-postgres sh -c 'createdb -U "$POSTGRES_USER" openwebui'
systemctl --user start terrella.target
until curl -fsS -m 2 http://127.0.0.1:4000/health/liveness; do sleep 2; done
journalctl --user -u terrella-litellm -b | grep -c 'Error creating deployment'    # 0
grep -c 'api_base: http://host.containers.internal:11434' ~/.config/terrella/litellm/config.yaml   # 1: neptune's own model
grep -c 'api_base: http://earth' ~/.config/terrella/litellm/config.yaml           # 11: earth's
```

A throwaway key with a small budget, then one call of each kind. Never `GET /health`: it
sends a paid request to every model.

```bash
# on neptune
set -a; . stack/.env; set +a
KEY=$(curl -fsS http://127.0.0.1:4000/key/generate \
        -H "Authorization: Bearer $LITELLM_MASTER_KEY" -H 'Content-Type: application/json' \
        -d '{"key_alias":"rehearsal","max_budget":0.25,"duration":"1h"}' \
      | python3 -c 'import json,sys; print(json.load(sys.stdin)["key"])')
ask() { curl -sS -m 180 "http://127.0.0.1:4000/v1/$1" -H "Authorization: Bearer $KEY" \
          -H 'Content-Type: application/json' -d "$2" | python3 -m json.tool | head -20; }

# a cloud model (a fraction of a cent)
ask chat/completions '{"model":"claude-haiku","messages":[{"role":"user","content":"Say hello in three words."}],"max_tokens":16}'
# neptune's own model, through the host gateway
ask chat/completions '{"model":"neptune/llama3.2:3b","messages":[{"role":"user","content":"Say hello in three words."}],"max_tokens":16}'
# one of earth's models, over the tailnet. The smallest: it loads 2.5 GB on earth's card.
ask completions '{"model":"local/fim","prompt":"def add(a, b):\n    return ","suffix":"\n","max_tokens":8}'
```

Each call is a row in the ledger, the first with a cost; the dashboards and the chat page
answer; Prometheus sees both machines' ollama:

```bash
# on neptune
podman exec terrella-postgres sh -c \
  'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "select model, spend from \"LiteLLM_SpendLogs\" order by \"startTime\""'
curl -s -o /dev/null -w 'grafana %{http_code}\n' http://127.0.0.1:3000/api/health
curl -s -o /dev/null -w 'chat page %{http_code}\n' http://127.0.0.1:8080/health
curl -s 'http://127.0.0.1:9090/api/v1/query?query=ollama_up' | python3 -m json.tool | grep -E '"node"|"value"' -A1
systemctl --user list-units 'terrella*' --no-legend | grep -v -E 'active +(running|exited|active)'   # nothing
```

**Found (2026-12-02):** run on neptune from this change's commit. The install said "machine
neptune, role home" and the gateway started with no deployment error. `claude-haiku` answered
in 1.1 s, `neptune/llama3.2:3b` in 5.7 s through the host gateway, and `local/fim` in 2.2 s
from earth over the tailnet, at the address from the `.env`. The ledger had the three rows,
Grafana answered, and `ollama_up` was 1 for both machines. Every port listened on
`127.0.0.1` only. One thing failed: the chat page restarted six times with `database
"openwebui" does not exist`, because the steps did not make it. With the `createdb` line
above the page answered within about 70 seconds; that line is now part of the steps.

Put it all away again, so that the cutover starts from nothing. The volumes are removed by
their exact names; they hold only the rehearsal:

```bash
# on neptune
systemctl --user stop terrella.target
podman volume rm terrella-postgres terrella-openwebui terrella-grafana terrella-prometheus
rm -f stack/.env && rm -rf ~/.config/terrella/env.d
```

## Part 2 — the cutover

One sitting. The window in which no gateway answers is the time the dump, the copy and the
restore take: minutes. Choose a moment when no unattended job is running or due, and hold
whatever starts such jobs until part 3 is done.

**1. On earth: stop what writes, then take the figures to compare.** Postgres stays up for
the dump; ollama is not touched.

```bash
# on earth
systemctl --user stop terrella-litellm.service terrella-openwebui.service \
  terrella-litellm-exporter.service terrella-grafana.service
mkdir -p ~/terrella-move && chmod 700 ~/terrella-move
figures() {
  podman exec terrella-postgres sh -c 'psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atc "
    select \$\$spend rows\$\$, count(*), sum(spend) from \"LiteLLM_SpendLogs\";
    select \$\$keys\$\$, count(*), sum(spend) from \"LiteLLM_VerificationToken\";
    select \$\$teams\$\$, count(*), sum(spend) from \"LiteLLM_TeamTable\";
    select \$\$tables\$\$, count(*) from information_schema.tables where table_schema = \$\$public\$\$"
  psql -U "$POSTGRES_USER" -d openwebui -Atc "
    select \$\$chats\$\$, count(*) from chat;
    select \$\$users\$\$, count(*) from \"user\";
    select \$\$tables\$\$, count(*) from information_schema.tables where table_schema = \$\$public\$\$"'
}
figures | tee ~/terrella-move/figures-earth.txt
```

**2. On earth: dump both databases, export the two volumes that hold files, take the
secrets file as it is.** Dump and restore, never the data directory: it is the portable
path ([fedora-migration.md](fedora-migration.md)). Prometheus starts fresh on neptune: its
series get a `node` label there, and it held 3 MB.

```bash
# on earth
podman exec terrella-postgres sh -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB"' | gzip > ~/terrella-move/litellm.sql.gz
podman exec terrella-postgres sh -c 'pg_dump -U "$POSTGRES_USER" -d openwebui'      | gzip > ~/terrella-move/openwebui.sql.gz
podman volume export terrella-openwebui | gzip > ~/terrella-move/openwebui-volume.tar.gz
podman volume export terrella-grafana   | gzip > ~/terrella-move/grafana-volume.tar.gz
install -m 600 ~/src/terrella-project/terrella/stack/.env ~/terrella-move/env
gzip -t ~/terrella-move/*.gz && ls -l ~/terrella-move
scp -pr ~/terrella-move neptune:
```

The secrets file is the one thing that cannot be made again: its `LITELLM_SALT_KEY` is what
reads the keys the gateway keeps in the ledger. It is copied, never generated, on the new
home (`generate-env.sh` refuses to overwrite a `.env`, and `--force` must not be used).

**3. On neptune: install with earth's secrets, and restore the ledger into an empty
database before the gateway has ever started.** A gateway that starts on an empty database
creates its tables, and the dump then collides with them.

```bash
# on neptune
cd ~/src/terrella-project/terrella && chmod 700 ~/terrella-move
git fetch origin && git checkout --detach origin/main      # the commit earth runs
install -m 600 ~/terrella-move/env stack/.env
echo 'OLLAMA_URL_EARTH=http://earth.<tailnet>:11434' >> stack/.env
stack/quadlet/install.sh                           # "machine neptune, role home"

systemctl --user start terrella-postgres.service   # creates the empty litellm database
podman exec terrella-postgres sh -c 'createdb -U "$POSTGRES_USER" openwebui'
gunzip -c ~/terrella-move/litellm.sql.gz \
  | podman exec -i terrella-postgres sh -c 'psql -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB"'
gunzip -c ~/terrella-move/openwebui.sql.gz \
  | podman exec -i terrella-postgres sh -c 'psql -q -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d openwebui'

systemctl --user start terrella-openwebui-volume.service terrella-grafana-volume.service
gunzip -c ~/terrella-move/openwebui-volume.tar.gz | podman volume import terrella-openwebui -
gunzip -c ~/terrella-move/grafana-volume.tar.gz   | podman volume import terrella-grafana -
# The tarball's own top entry can take the volume from Grafana's user (uid 472):
podman unshare chown 472:0 "$(podman volume inspect terrella-grafana --format '{{.Mountpoint}}')"
```

**4. On neptune: the same figures, before anything starts.** Paste the `figures` function
from step 1, then:

```bash
# on neptune
figures | tee ~/terrella-move/figures-neptune.txt     # figures-earth.txt came across in step 2
diff ~/terrella-move/figures-earth.txt ~/terrella-move/figures-neptune.txt && echo "the same, to the cent"
```

Do not go on with a difference.

> **Found (2026-12-02):** the two files were identical: 72,300 spend rows, 37 keys, 3 teams,
> 71 and 44 tables, 22 chats, 1 user, and the same sums to the last digit. From the writers'
> stop on earth to this comparison took under two minutes: the two dumps are 17 MB and 1 MB
> compressed, and the chat page's volume, almost 1 GB, is most of the copy.

**5. On neptune: start, and try a key that existed before the move.**

```bash
# on neptune
systemctl --user start terrella.target
until curl -fsS -m 2 http://127.0.0.1:4000/health/liveness; do sleep 2; done
journalctl --user -u terrella-litellm -b | grep -c 'Error creating deployment'    # 0
read -rs -p 'an existing virtual key: ' KEY; echo
curl -sS http://127.0.0.1:4000/key/info -H "Authorization: Bearer $KEY" \
  | python3 -c 'import json,sys; i=json.load(sys.stdin)["info"]; print(i.get("key_alias"), "spent", i.get("spend"), "of", i.get("max_budget"))'
```

The alias, the spend and the budget are the ones the key had on earth. Then the three calls
of the rehearsal with that key, the dashboards, and `ollama_up` for both machines.

> **Found (2026-12-02):** the key kept its alias, spend and budget, and the chat page came up
> at once with no restart, its database being there this time. The existing key belonged to
> a team that may use cloud models only, so the gateway refused its two local calls, as it
> should: make those two with a throwaway key from the master key, as the rehearsal does.

**6. Move the tailnet ports, then repoint the clients.** Only now can anything outside
neptune reach the new home.

```bash
# on earth
tailscale serve --tcp=4000 off && tailscale serve --tcp=3000 off
# on neptune
tailscale serve --bg --tcp 4000 tcp://127.0.0.1:4000     # the gateway
tailscale serve --bg --tcp 3000 tcp://127.0.0.1:3000     # Grafana
tailscale serve --bg --tcp 8080 tcp://127.0.0.1:8080     # the chat page
tailscale serve status
```

> **Found (2026-12-02):** both `off` commands were accepted and left earth with "No serve
> config". The gateway answered on neptune's tailnet name 3 minutes 40 seconds after the
> writers were stopped on earth.

Everything that said `earth:4000` now says `neptune:4000`: `OPENAI_BASE_URL` on the other
machines, the Continue config (`stack/scripts/sync-continue-config.sh` takes the base URL),
bookmarks for the gateway's UI, Grafana (`neptune:3000`) and the chat page
(`neptune:8080`), and whatever starts unattended jobs. The keys do not change. The docs that
name earth as the gateway's address
([cross-machine-access.md](../operations/cross-machine-access.md),
[machines.md](../../deploy/earth/machines.md)) are corrected in the pull request that
records the move.

**7. On earth: become a serving machine.** The line in earth's own `stack/.env` is what
keeps a later `install.sh` there from bringing the old home back up beside the new one.

```bash
# on earth, with main checked out
cd ~/src/terrella-project/terrella
echo 'TERRELLA_ROLE=serving' >> stack/.env
stack/quadlet/install.sh             # "machine earth, role serving": stops the eight
                                     # containers and takes their unit files out
systemctl --user is-active ollama.service terrella-inference.target    # active, active
podman ps --format '{{.Names}}' | grep '^terrella-' || echo "no container of the stack runs on earth"
```

earth's volumes, its rendered files and its `.env` stay where they are: they are the way
back. The gaming toggle works as before (`systemctl --user stop
terrella-inference.target`), and now frees the card without taking the gateway down.

## Part 3 — after the move

- A call from another machine through `neptune:4000`, and its row in the ledger. *Done
  2026-12-02, from earth.*
- A scheduled job, started by whatever starts them, runs to its end. *Done 2026-12-02: an
  unattended job on earth called the gateway on neptune from its container, and its cost is
  in the moved ledger.*
- **earth asleep.** Suspend earth and ask for a `local/` role: the request fails with a
  connection error in under a minute, and `claude-haiku` and `neptune/llama3.2:3b` answer
  meanwhile. `ollama_up{node="earth"}` reads 0 in Grafana. Wake earth: the role answers again
  with no restart of anything.
- The ledger has a backup on its new home ([maintenance.md](../operations/maintenance.md#backup-the-databases)).
- `~/terrella-move` on both machines holds a copy of the secrets and of the ledger: remove
  it once the new home has run for a week (`rm -r ~/terrella-move`).

## The way back

While earth's volumes are untouched, going back is short. Calls made through neptune since
the cutover are in neptune's ledger only: either accept losing them, or carry the ledger
back with steps 1 to 4 run in the other direction.

```bash
# on neptune
tailscale serve --tcp=4000 off; tailscale serve --tcp=3000 off; tailscale serve --tcp=8080 off
systemctl --user stop terrella.target
# on earth
cd ~/src/terrella-project/terrella
sed -i '/^TERRELLA_ROLE=/d' stack/.env
stack/quadlet/install.sh             # "machine earth, role home"
systemctl --user start terrella.target
tailscale serve --bg --tcp 4000 tcp://127.0.0.1:4000 && tailscale serve --bg --tcp 3000 tcp://127.0.0.1:3000
```

## Not part of this move

- The unattended agents and their scheduler follow once the new home has run for a week.
- Roles that are served by both machines, and neptune's GPU models: they follow the cards
  (#99).
- The encrypted secret store (#27): the secrets file was copied this once, by decision
  (ADR-0010's note), and #27 is done on the new home.
- An up-or-down signal for each machine on the dashboards (#103).
