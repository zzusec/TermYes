"""Read installed CLI metadata without importing packages or running their binaries."""
from configparser import ConfigParser, Error as ConfigError
from email.parser import HeaderParser
import json
import os
import re
from typing import NamedTuple


ACP_REGISTRY = "https://cdn.agentclientprotocol.com/registry/v1/latest/registry.json"
COMMAND = re.compile(r"[a-zA-Z0-9][a-zA-Z0-9._+-]{0,127}")
NPM_NAME = re.compile(r"(?:@[a-z0-9][a-z0-9._-]*/)?[a-z0-9][a-z0-9._-]*")
AGENT = re.compile(r"\b(?:(?:coding|code|software engineering|ai|llm)[ -](?:agent|assistant|copilot)"
                   r"|ai pair programm(?:er|ing))\b", re.I)
NPM_REGISTRY = "https://registry.npmjs.org"


class Installation(NamedTuple):
    client: str
    version: str
    channel: str
    package: str


def acp_packages(fetch_text):
    # ACP pins can lag upstream. Use package identities only, never commands or URLs.
    packages = set()
    try:
        agents = json.loads(fetch_text(ACP_REGISTRY))["agents"]
    except Exception:
        return packages  # Local descriptions still work offline.
    if not isinstance(agents, list):
        return packages
    for agent in agents:
        try:
            distribution = agent.get("distribution", {})
            npm = distribution.get("npx", {}).get("package", "")
            python = distribution.get("uvx", {}).get("package", "")
            if npm:
                packages.add(("npm", re.sub(r"@[^@/]+$", "", npm)))
            if python:
                packages.add(("PyPI", pypi_name(python.split("==", 1)[0])))
        except (TypeError, AttributeError):
            continue
    return packages


def read_metadata(path):
    if not path.is_file() or path.stat().st_size > 1024 * 1024:
        raise ValueError("缺少安装记录或记录过大")
    return path.read_text(encoding="utf-8")


def linked(entry, target):
    return entry.is_file() and os.access(entry, os.X_OK) and target.is_file() and entry.samefile(target)


def npm_agents(modules, directory, packages):
    for pattern in ("*/package.json", "@*/*/package.json"):
        for path in modules.glob(pattern):
            try:
                name = path.parent.relative_to(modules).as_posix()
                if len(name) > 214 or not NPM_NAME.fullmatch(name):
                    continue
                data = json.loads(read_metadata(path))
                registry = data.get("publishConfig", {}).get("registry", NPM_REGISTRY).rstrip("/")
                if data.get("name") != name or data.get("private") or registry != NPM_REGISTRY:
                    continue
                if ("npm", name) not in packages:
                    description = data.get("description", "")
                    keywords = data.get("keywords", [])
                    if not AGENT.search(description) and not any(AGENT.fullmatch(word) for word in keywords):
                        continue
                    if re.search(r"\b(?:client|proxy|plugins?|tools?) for\b", description, re.I):
                        continue
                bins = data.get("bin")
                if isinstance(bins, str):
                    bins = {path.parent.name: bins}
                for command, target in bins.items():
                    if not COMMAND.fullmatch(command):
                        continue
                    executable = (path.parent / target).resolve()
                    if path.parent.resolve() in executable.parents and linked(directory / command, executable):
                        yield Installation(command, data["version"], "npm", name)
                        break
            except (OSError, ValueError, KeyError, TypeError, AttributeError, RuntimeError):
                continue


def pypi_name(name):
    return re.sub(r"[-_.]+", "-", name).lower()


def python_agents(home, packages):
    for tools in (home / ".local/share/uv/tools", home / ".local/share/pipx/venvs", home / ".local/pipx/venvs"):
        for venv in tools.glob("*"):
            name = pypi_name(venv.name)
            if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,127}", name):
                continue
            for info in venv.glob("lib/python*/site-packages/" + name.replace("-", "_") + "-*.dist-info"):
                try:
                    if (info / "direct_url.json").exists():
                        continue
                    data = HeaderParser().parsestr(read_metadata(info / "METADATA"))
                    if pypi_name(data["Name"]) != name:
                        continue
                    if ("PyPI", name) not in packages and not AGENT.search(data.get("Summary", "")):
                        continue
                    entries = ConfigParser(interpolation=None)
                    entries.optionxform = str
                    entries.read_string(read_metadata(info / "entry_points.txt"))
                    for command in entries["console_scripts"]:
                        if COMMAND.fullmatch(command) and linked(home / ".local/bin" / command, venv / "bin" / command):
                            yield Installation(command, data["Version"], "PyPI", name)
                            break
                except (OSError, ValueError, KeyError, TypeError, ConfigError):
                    continue


def brew_agents(directory):
    for formula in (directory.parent / "Cellar").glob("*/*/.brew/*.rb"):
        try:
            name = formula.stem
            keg = formula.parent.parent
            if not COMMAND.fullmatch(name) or keg.parent.name != name:
                continue
            if not linked(directory / name, keg / "bin" / name):
                continue
            desc = re.search(r'^\s*desc "([^"]+)"', read_metadata(formula), re.M)
            if not desc or not AGENT.search(desc.group(1)):
                continue
            source = json.loads(read_metadata(keg / "INSTALL_RECEIPT.json"))["source"]
            if source["tap"] == "homebrew/core" and source["spec"] == "stable":
                yield Installation(name, source["versions"]["stable"], "Homebrew", name)
        except (OSError, ValueError, KeyError, TypeError, RecursionError):
            continue


def installed_agents(home, directories, packages):
    for directory in dict.fromkeys([*directories, home / ".npm-global/bin", home / ".bun/bin"]):
        if not directory.is_absolute() or directory.name != "bin":
            continue
        yield from npm_agents(directory.parent / "lib/node_modules", directory, packages)
        if directory == home / ".bun/bin":
            yield from npm_agents(home / ".bun/install/global/node_modules", directory, packages)
        yield from brew_agents(directory)
    yield from python_agents(home, packages)
