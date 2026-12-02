"""stack/quadlet/install.sh, run on a copy of the stack tree.

The script is run as each machine in each role against stand-ins for podman,
systemctl and hostname, into a throwaway HOME, so nothing of the machine the
tests run on is read or changed: not its units, not its stack/.env.
"""

import os
import re
import shutil
import stat
import subprocess
from dataclasses import dataclass
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parent.parent
STACK = REPO / "stack"
GATEWAY_CONFIG = STACK / "observability/litellm/config.yaml"
HOST_GATEWAY = "http://host.containers.internal:11434"
SYSTEM_TOOLS = (
    "bash", "sed", "sort", "tr", "tail", "cut", "grep", "cat", "mkdir", "chmod", "install", "cp",
    "rm", "basename", "dirname", "uname",
)  # fmt: skip

ENV = """\
POSTGRES_USER=litellm
POSTGRES_PASSWORD=pg-secret
POSTGRES_DB=litellm
OPENWEBUI_DB=openwebui
LITELLM_MASTER_KEY=sk-master-test
LITELLM_SALT_KEY=salt-test
GRAFANA_ADMIN_PASSWORD=graf-secret
LITELLM_EXPORTER_API_KEY=
ANTHROPIC_API_KEY=ant-test
GEMINI_API_KEY=
OPENAI_API_KEY=
GITHUB_PAT=ghp_test
"""

# The units of the stack, as stack/quadlet holds them.
CONTAINERS = sorted(p.name for p in (STACK / "quadlet").glob("*.container"))
VOLUMES_AND_NETWORK = sorted(
    p.name for pattern in ("*.volume", "*.network") for p in (STACK / "quadlet").glob(pattern)
)
TARGETS = ["terrella-inference.target", "terrella.target"]
# What neptune's profile adds to the stack's units when neptune is the home.
NEPTUNE_EXPORTER = "terrella-ollama-exporter-earth.container"
NEPTUNE_DROPIN = "terrella-litellm.container.d"


def _stand_in(path: Path, body: str) -> None:
    path.write_text("#!/bin/sh\n" + body)
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


@dataclass
class Machine:
    """A copy of the stack tree, a throwaway HOME, and the stand-ins' log."""

    stack: Path
    home: Path
    tools: Path
    log: Path

    def run(
        self, *args: str, hostname: str = "earth", **env: str
    ) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [str(self.tools / "bash"), str(self.stack / "quadlet/install.sh"), *args],
            env={
                "PATH": str(self.tools),
                "HOME": str(self.home),
                "FAKE_LOG": str(self.log),
                "FAKE_HOSTNAME": hostname,
                **env,
            },
            capture_output=True,
            text=True,
            check=False,
            timeout=60,
        )

    def ok(self, *args: str, **more: str) -> subprocess.CompletedProcess[str]:
        done = self.run(*args, **more)
        assert done.returncode == 0, done.stderr + done.stdout
        return done

    def set_env(self, *extra: str, base: str = ENV) -> None:
        (self.stack / ".env").write_text(base + "".join(line + "\n" for line in extra))

    def calls(self) -> list[str]:
        return self.log.read_text().splitlines() if self.log.exists() else []

    @property
    def cfg(self) -> Path:
        return self.home / ".config/terrella"

    def gateway(self) -> str:
        return (self.cfg / "litellm/config.yaml").read_text()

    def api_bases(self) -> set[str]:
        return set(re.findall(r"api_base: (\S+)", self.gateway()))

    def quadlets(self) -> list[str]:
        folder = self.home / ".config/containers/systemd"
        return sorted(p.name for p in folder.iterdir()) if folder.is_dir() else []

    def plain_units(self) -> list[str]:
        folder = self.home / ".config/systemd/user"
        return sorted(p.name for p in folder.iterdir()) if folder.is_dir() else []

    def written(self) -> list[Path]:
        return sorted(p for p in self.home.rglob("*") if p.is_file())


@pytest.fixture
def machine(tmp_path: Path) -> Machine:
    tools = tmp_path / "tools"
    tools.mkdir()
    for name in SYSTEM_TOOLS:
        found = shutil.which(name)
        assert found, f"{name} is needed to run these tests"
        (tools / name).symlink_to(found)
    _stand_in(tools / "podman", 'echo "podman $*" >> "$FAKE_LOG"\n')
    _stand_in(tools / "systemctl", 'echo "systemctl $*" >> "$FAKE_LOG"\n')
    _stand_in(tools / "hostname", 'echo "$FAKE_HOSTNAME"\n')
    stack = tmp_path / "tree/stack"
    shutil.copytree(
        STACK, stack, ignore=shutil.ignore_patterns(".env", "eval", "__pycache__", "tests", "data")
    )
    home = tmp_path / "home"
    home.mkdir()
    made = Machine(stack, home, tools, tmp_path / "calls.log")
    made.set_env()
    return made


# ── the tree itself ────────────────────────────────────────────────────────


def test_the_gateway_config_names_a_machine_for_every_local_model():
    """`127.0.0.1` in the tree would mean whichever machine the gateway runs on."""
    text = GATEWAY_CONFIG.read_text()
    local = [b for b in re.findall(r"api_base: (\S+)", text) if ":11434" in b]
    assert len(local) >= 12
    for base in local:
        assert re.fullmatch(r"http://(earth|neptune):11434(/v1)?", base), base
    assert "127.0.0.1" not in text and "localhost" not in text


def test_the_catalog_generator_names_the_machine_too():
    script = (STACK / "scripts/update-litellm-config.sh").read_text()
    assert "127.0.0.1:11434" not in script
    assert 'CATALOG_NODE="earth"' in script
    assert "api_base: http://%s:11434" in script


# ── earth, the home today ───────────────────────────────────────────────────


def test_on_earth_its_own_models_go_through_the_host_gateway(machine):
    machine.ok()
    assert machine.api_bases() == {HOST_GATEWAY, HOST_GATEWAY + "/v1", "http://neptune:11434"}
    # Nothing but those addresses differs from the tree's file.
    expected = GATEWAY_CONFIG.read_text().replace("http://earth:11434", HOST_GATEWAY)
    assert machine.gateway() == expected


def test_the_machine_is_this_one_when_none_is_named(machine):
    machine.ok(hostname="neptune.example.net")
    assert "http://earth:11434" in machine.api_bases()
    assert "http://neptune:11434" not in machine.api_bases()


def test_earth_gets_every_unit_and_ollama_as_a_user_unit(machine):
    done = machine.ok()
    assert "machine earth, role home" in done.stdout
    assert machine.quadlets() == sorted(CONTAINERS + VOLUMES_AND_NETWORK)
    assert machine.plain_units() == sorted([*TARGETS, "ollama.service"])
    assert machine.calls()[-2:] == [
        "systemctl --user daemon-reload",
        "systemctl --user enable terrella.target terrella-inference.target ollama.service",
    ]
    images = [c for c in machine.calls() if c.startswith("podman image exists ")]
    assert len(images) == 7  # the two exporters share an image
    quadlet = STACK / "quadlet"
    assert (machine.cfg / "prometheus/prometheus.yml").read_text() == (
        quadlet / "config/prometheus.yml"
    ).read_text()
    assert not list((machine.cfg / "env.d").glob("ollama-exporter-*"))


def test_the_env_is_split_so_no_service_sees_anothers_secrets(machine):
    machine.ok()
    env_d = machine.cfg / "env.d"
    assert stat.S_IMODE(env_d.stat().st_mode) == 0o700
    files = {p.name: p.read_text() for p in env_d.iterdir()}
    assert sorted(files) == [
        "github-mcp.env",
        "grafana.env",
        "litellm-exporter.env",
        "litellm.env",
        "openwebui.env",
        "postgres.env",
    ]
    assert all(stat.S_IMODE(p.stat().st_mode) == 0o600 for p in env_d.iterdir())
    assert (
        files["postgres.env"]
        == "POSTGRES_USER=litellm\nPOSTGRES_PASSWORD=pg-secret\nPOSTGRES_DB=litellm\n"
    )
    assert "LITELLM_SALT_KEY=salt-test\n" in files["litellm.env"]
    assert (
        "DATABASE_URL=postgresql://litellm:pg-secret@terrella-postgres:5432/litellm\n"
        in files["litellm.env"]
    )
    assert "terrella-postgres:5432/openwebui\n" in files["openwebui.env"]
    assert (
        "salt-test" not in files["openwebui.env"] + files["grafana.env"] + files["github-mcp.env"]
    )
    assert files["github-mcp.env"] == "GITHUB_PERSONAL_ACCESS_TOKEN=ghp_test\n"


def test_an_env_the_machine_did_not_generate_is_taken_as_it_is(machine):
    """At a move the old home's .env is copied across: other lines in it do no harm."""
    machine.set_env("# carried from the old home", "SOMETHING_ELSE=1")
    machine.ok()
    assert "LITELLM_SALT_KEY=salt-test\n" in (machine.cfg / "env.d/litellm.env").read_text()


def test_the_home_needs_its_env_and_says_so_before_writing_anything(machine):
    (machine.stack / ".env").unlink()
    done = machine.run()
    assert done.returncode == 1 and ".env missing" in done.stderr
    assert machine.written() == [] and machine.calls() == []


# ── neptune, the home after the move ───────────────────────────────────────


def test_on_neptune_its_own_model_goes_through_the_host_gateway_and_earths_to_earth(machine):
    machine.ok("--host", "neptune")
    assert machine.api_bases() == {HOST_GATEWAY, "http://earth:11434", "http://earth:11434/v1"}
    text = machine.gateway()
    neptune_route = text[text.index("model_name: neptune/llama3.2:3b") :]
    assert f"api_base: {HOST_GATEWAY}\n" in neptune_route and "earth" not in neptune_route
    assert text.count("api_base: http://earth:11434") == 11


def test_an_address_from_the_machines_env_replaces_a_bare_name(machine):
    machine.set_env("OLLAMA_URL_EARTH=http://earth.example.ts.net:11434/")
    machine.ok("--host", "neptune")
    there = "http://earth.example.ts.net:11434"
    assert machine.api_bases() == {HOST_GATEWAY, there, there + "/v1"}
    assert (
        machine.cfg / "env.d/ollama-exporter-earth.env"
    ).read_text() == f"OLLAMA_BASE_URL={there}\n"


def test_an_address_for_this_machine_itself_is_not_used(machine):
    machine.set_env("OLLAMA_URL_NEPTUNE=http://elsewhere.example:11434")
    machine.ok("--host", "neptune")
    assert HOST_GATEWAY in machine.api_bases()
    assert "http://elsewhere.example:11434" not in machine.api_bases()


def test_an_address_for_this_machine_itself_is_not_even_read(machine):
    """The same .env may travel with the stack: a line about the machine it lands on is inert."""
    machine.set_env("OLLAMA_URL_NEPTUNE='not an address'")
    machine.ok("--host", "neptune")
    assert machine.api_bases() == {HOST_GATEWAY, "http://earth:11434", "http://earth:11434/v1"}


@pytest.mark.parametrize(
    "address",
    [
        "earth.example:11434",
        "http://earth.example:11434/v1",
        "http://a|b:1",
        "http://a b:1",
        "http://a&b",
        "ftp://x",
    ],
)
def test_an_address_that_is_not_a_plain_one_stops_it_before_anything_is_written(machine, address):
    machine.set_env(f"OLLAMA_URL_EARTH='{address}'")
    done = machine.run("--host", "neptune")
    assert done.returncode == 2 and "OLLAMA_URL_EARTH is not a plain address" in done.stderr
    assert machine.written() == [] and machine.calls() == []


def test_neptune_gets_no_ollama_unit_and_an_exporter_for_earth(machine):
    machine.ok("--host", "neptune")
    assert machine.quadlets() == sorted(
        [*CONTAINERS, *VOLUMES_AND_NETWORK, NEPTUNE_EXPORTER, NEPTUNE_DROPIN]
    )
    assert machine.plain_units() == TARGETS
    assert (
        machine.calls()[-1] == "systemctl --user enable terrella.target terrella-inference.target"
    )
    assert not any("ollama.service" in call for call in machine.calls())
    assert (
        machine.cfg / "env.d/ollama-exporter-earth.env"
    ).read_text() == "OLLAMA_BASE_URL=http://earth:11434\n"
    assert stat.S_IMODE((machine.cfg / "env.d/ollama-exporter-earth.env").stat().st_mode) == 0o600


def test_neptunes_prometheus_watches_both_machines_ollama(machine):
    machine.ok("--host", "neptune")
    text = (machine.cfg / "prometheus/prometheus.yml").read_text()
    assert text == (STACK / "quadlet/hosts/neptune/prometheus.yml").read_text()
    targets = re.findall(r'targets: \["([^"]+)"\]\s+labels:\s+node: (\w+)', text)
    assert targets == [
        ("terrella-ollama-exporter:11435", "neptune"),
        ("terrella-ollama-exporter-earth:11435", "earth"),
    ]
    assert 'targets: ["terrella-litellm-exporter:11436"]' in text


def test_neptunes_gateway_gives_up_on_a_machine_that_is_away(machine):
    """Earth sleeps: a drop-in on neptune only bounds how long a connection is tried."""
    machine.ok("--host", "neptune")
    folder = machine.home / ".config/containers/systemd" / NEPTUNE_DROPIN
    assert [p.name for p in folder.iterdir()] == ["10-absent-machine.conf"]
    text = (folder / "10-absent-machine.conf").read_text()
    assert (
        text
        == (STACK / "quadlet/hosts/neptune" / NEPTUNE_DROPIN / "10-absent-machine.conf").read_text()
    )
    settings = [line for line in text.splitlines() if line and not line.startswith("#")]
    assert settings == ["[Container]", "Sysctl=net.ipv4.tcp_syn_retries=2"]
    # The unit itself is the stack's own, unchanged: earth's gateway is not touched.
    unit = machine.home / ".config/containers/systemd/terrella-litellm.container"
    assert unit.read_text() == (STACK / "quadlet/terrella-litellm.container").read_text()
    assert "Sysctl" not in unit.read_text()


def test_earth_gets_no_drop_in(machine):
    machine.ok()
    assert not any(p.is_dir() for p in (machine.home / ".config/containers/systemd").iterdir())


def test_a_drop_in_for_a_unit_the_machine_does_not_get_is_refused(machine):
    stray = machine.stack / "quadlet/hosts/neptune/terrella-nothing.container.d"
    stray.mkdir()
    (stray / "10-x.conf").write_text("[Container]\nSysctl=a=b\n")
    done = machine.run("--host", "neptune")
    assert (
        done.returncode == 2
        and "changes a unit this machine does not get: terrella-nothing.container" in done.stderr
    )
    assert machine.written() == []


def test_the_exporter_unit_reads_its_address_from_the_file_the_install_writes():
    unit = (STACK / "quadlet/hosts/neptune/terrella-ollama-exporter-earth.container").read_text()
    assert "EnvironmentFile=%h/.config/terrella/env.d/ollama-exporter-earth.env\n" in unit
    assert "OLLAMA_BASE_URL" not in unit.split("[Unit]", 1)[1]
    assert "ContainerName=terrella-ollama-exporter-earth\n" in unit
    assert "PublishPort" not in unit


# ── a machine that only serves models ──────────────────────────────────────


def test_a_serving_machine_gets_ollama_and_the_targets_and_nothing_of_the_stack(machine):
    (machine.stack / ".env").unlink()  # it holds no secret and needs none
    done = machine.ok("--role", "serving")
    assert "machine earth, role serving" in done.stdout
    assert machine.quadlets() == []
    assert machine.plain_units() == sorted([*TARGETS, "ollama.service"])
    assert not machine.cfg.exists()
    assert machine.calls() == [
        "systemctl --user daemon-reload",
        "systemctl --user enable terrella.target terrella-inference.target ollama.service",
    ]


def test_the_old_home_is_switched_off_when_it_becomes_a_serving_machine(machine):
    machine.ok()
    before = machine.gateway()
    machine.log.unlink()
    machine.ok("--role", "serving")
    # Every container is stopped and its unit file taken out; the volumes' and
    # the network's stay, and so does everything rendered: the way back.
    assert machine.quadlets() == VOLUMES_AND_NETWORK
    stops = [c for c in machine.calls() if c.startswith("systemctl --user stop ")]
    assert stops == [
        f"systemctl --user stop {name.removesuffix('.container')}.service" for name in CONTAINERS
    ]
    assert machine.calls().index(stops[-1]) < machine.calls().index(
        "systemctl --user daemon-reload"
    )
    assert machine.gateway() == before
    assert machine.plain_units() == sorted([*TARGETS, "ollama.service"])


def test_the_units_of_another_machines_profile_are_taken_out_too(machine):
    machine.ok("--host", "neptune")
    machine.ok("--host", "neptune", "--role", "serving")
    assert (
        machine.quadlets() == VOLUMES_AND_NETWORK
    )  # the exporter for earth and the drop-in went too


def test_and_back_to_home_puts_every_unit_in_again(machine):
    machine.ok("--role", "serving")
    machine.ok("--role", "home")
    assert machine.quadlets() == sorted(CONTAINERS + VOLUMES_AND_NETWORK)


def test_a_machine_remembers_its_role_in_its_own_env(machine):
    machine.set_env("TERRELLA_ROLE=serving")
    assert "role serving" in machine.ok().stdout
    assert machine.quadlets() == []
    # The flag is nearer than the file, and the file nearer than the environment.
    assert "role home" in machine.ok("--role", "home").stdout
    machine.set_env('TERRELLA_ROLE="serving"')
    assert "role serving" in machine.ok(TERRELLA_ROLE="home").stdout
    machine.set_env()
    assert "role serving" in machine.ok(TERRELLA_ROLE="serving").stdout


# ── asking without changing ────────────────────────────────────────────────


# The stack's own quadlets in the order the install takes them: containers, the network, volumes.
STACK_QUADLETS = [
    *CONTAINERS,
    "terrella.network",
    *[name for name in VOLUMES_AND_NETWORK if name.endswith(".volume")],
]


@pytest.mark.parametrize(
    ("args", "expected"),
    [
        ((), [*STACK_QUADLETS, *TARGETS, "ollama.service"]),
        (
            ("--host", "neptune"),
            [*STACK_QUADLETS, NEPTUNE_EXPORTER, "10-absent-machine.conf", *TARGETS],
        ),
        (("--role", "serving"), [*TARGETS, "ollama.service"]),
        (("--host=neptune", "--role=serving"), TARGETS),
    ],
)
def test_list_units_names_the_files_and_touches_nothing(machine, args, expected):
    (machine.stack / ".env").unlink()
    done = machine.ok(*args, "--list-units")
    listed = [Path(line) for line in done.stdout.splitlines()]
    assert [p.name for p in listed] == expected
    assert all(p.is_file() and machine.stack in p.parents for p in listed)
    assert machine.written() == [] and machine.calls() == []


def test_check_says_what_it_would_do_and_touches_nothing(machine):
    done = machine.ok("--check", "--host", "neptune")
    assert (
        "would: install -m 644" in done.stdout
        and "would: systemctl --user daemon-reload" in done.stdout
    )
    assert machine.written() == []
    assert all(call.startswith("podman image exists ") for call in machine.calls())


def test_the_host_may_come_from_the_environment(machine):
    machine.ok(TERRELLA_HOST="neptune")
    assert "http://earth:11434" in machine.api_bases()


# ── refusals ───────────────────────────────────────────────────────────────


@pytest.mark.parametrize(
    ("args", "message"),
    [
        (("--host", "Earth"), "not a machine name"),
        (("--host", "a/b"), "not a machine name"),
        (("--host", "-x"), "not a machine name"),
        (("--host",), "install.sh --host NAME"),
        (("--role", "primary"), "the role is home or serving"),
        (("--role",), "install.sh --role ROLE"),
        (("--force",), "unknown argument: --force"),
    ],
)
def test_what_it_does_not_understand_it_refuses(machine, args, message):
    done = machine.run(*args)
    assert done.returncode == 2 and message in done.stderr
    assert machine.written() == [] and machine.calls() == []


def test_a_role_in_the_env_that_is_no_role_is_refused(machine):
    machine.set_env("TERRELLA_ROLE=primary")
    done = machine.run()
    assert done.returncode == 2 and "the role is home or serving, not 'primary'" in done.stderr
    assert machine.written() == []


@pytest.mark.parametrize(
    ("line", "message"),
    [
        ("OLLAMA_USER_UNIT=maybe", "OLLAMA_USER_UNIT is yes or no"),
        ("COLOUR=blue", "unknown setting 'COLOUR'"),
    ],
)
def test_a_profile_it_cannot_read_is_refused(machine, line, message):
    (machine.stack / "quadlet/hosts/neptune/host.conf").write_text(line + "\n")
    done = machine.run("--host", "neptune")
    assert done.returncode == 2 and message in done.stderr
    assert machine.written() == []


def test_a_profile_may_not_carry_a_unit_the_stack_already_has(machine):
    clash = machine.stack / "quadlet/hosts/neptune/terrella-grafana.container"
    clash.write_text((machine.stack / "quadlet/terrella-grafana.container").read_text())
    done = machine.run("--host", "neptune")
    assert (
        done.returncode == 2
        and "terrella-grafana.container is in stack/quadlet and in hosts/neptune" in done.stderr
    )
    assert machine.written() == []


def test_a_profile_may_set_the_role_a_machine_has_by_default(machine):
    profile = machine.stack / "quadlet/hosts/earth"
    profile.mkdir()
    (profile / "host.conf").write_text("# after the move\nROLE=serving\n\nOLLAMA_USER_UNIT=yes\n")
    assert "role serving" in machine.ok().stdout
    assert "role home" in machine.ok("--role", "home").stdout


def test_help_lists_every_form(machine):
    done = machine.ok("--help")
    assert [line.split()[1] for line in done.stderr.splitlines()] == [
        "render",
        "--check",
        "--host",
        "--role",
        "--list-units",
    ]
    assert machine.written() == []


def test_every_profile_in_the_tree_is_one_the_install_accepts(machine):
    for profile in sorted((STACK / "quadlet/hosts").iterdir()):
        machine.ok("--host", profile.name, "--list-units")
        assert os.access(STACK / "quadlet/install.sh", os.X_OK)
