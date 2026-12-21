"""Load Microsoft SqlServer module assemblies for pythonnet/CoreCLR."""

from __future__ import annotations

import os
import platform
import re
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

MODULE_VERSION = "22.4.5.1"
MANIFEST_NAME = "SqlServer.psd1"


class ModuleLoadError(RuntimeError):
    """The Microsoft SqlServer module could not be located or loaded."""


@dataclass(frozen=True)
class Runtime:
    """Loaded .NET runtime and SqlServer module assembly locations."""

    manifest: Path
    coreclr_dir: Path
    clr: Any


_runtime: Runtime | None = None


def _manifest_from_path(path: Path) -> Path | None:
    path = path.expanduser()
    if path.is_dir():
        candidate = path / MANIFEST_NAME
        if candidate.is_file():
            return candidate
        return None
    if path.is_file():
        return path
    return None


def find_sqlserver_manifest(module_path: str | os.PathLike[str] | None = None) -> Path:
    """Locate the SqlServer 22.4.5.1 module manifest."""
    explicit = module_path or os.environ.get("MSSQLDUMP_MODULE_PATH")
    if explicit:
        candidate = _manifest_from_path(Path(explicit))
        if candidate is None:
            raise ModuleLoadError(f"SqlServer module manifest not found: {explicit}")
        manifest = candidate
    else:
        dirs: list[Path] = []
        module_path_env = os.environ.get("PSModulePath", "")  # noqa: SIM112
        for entry in module_path_env.split(os.pathsep):
            if entry:
                dirs.append(Path(entry))
        home = Path.home()
        program_files = os.environ.get("ProgramFiles", r"C:\Program Files")  # noqa: SIM112
        dirs.extend(
            [
                home / ".local/share/powershell/Modules",
                Path("/usr/local/share/powershell/Modules"),
                home / "Documents/PowerShell/Modules",
                home / "Documents/WindowsPowerShell/Modules",
                Path(program_files) / "PowerShell/Modules",
                Path(program_files) / "WindowsPowerShell/Modules",
            ],
        )
        manifest = None
        for base in dirs:
            for candidate in (
                base / "SqlServer" / MODULE_VERSION / MANIFEST_NAME,
                base / "SqlServer" / MANIFEST_NAME,
            ):
                if candidate.is_file():
                    manifest = candidate
                    break
            if manifest is not None:
                break
        if manifest is None:
            raise ModuleLoadError(
                "SqlServer 22.4.5.1 not found. Install it or pass --module-path.",
            )

    assert manifest is not None
    if manifest.name.lower() != MANIFEST_NAME.lower():
        raise ModuleLoadError("Pass a path to the SqlServer.psd1 module manifest.")

    try:
        text = manifest.read_text(encoding="utf-8-sig")
    except OSError as exc:
        raise ModuleLoadError(f"Cannot read SqlServer module manifest: {manifest}") from exc
    match = re.search(r"ModuleVersion\s*=\s*['\"]([^'\"]+)['\"]", text)
    if match is None or match.group(1) != MODULE_VERSION:
        raise ModuleLoadError("The supplied SqlServer module must be version 22.4.5.1.")
    return manifest


def ensure_loaded(module_path: str | os.PathLike[str] | None = None) -> Runtime:
    """Load the SqlServer assemblies once and return the runtime."""
    global _runtime
    if _runtime is not None:
        return _runtime

    manifest = find_sqlserver_manifest(module_path)
    coreclr_dir = manifest.parent / "coreclr"
    if not coreclr_dir.is_dir():
        raise ModuleLoadError(f"SqlServer coreclr assemblies not found: {coreclr_dir}")

    runtime_dir = coreclr_dir / "runtimes" / ("win" if platform.system() == "Windows" else "unix")
    sqlclient_candidates = sorted((runtime_dir / "lib").glob("net*/Microsoft.Data.SqlClient.dll"))
    if not sqlclient_candidates:
        raise ModuleLoadError(f"Microsoft.Data.SqlClient.dll not found in {runtime_dir}")

    for path in (coreclr_dir, sqlclient_candidates[-1].parent):
        entry = str(path)
        if entry not in sys.path:
            sys.path.insert(0, entry)

    import pythonnet

    pythonnet.load("coreclr")
    import clr

    for name in (
        "Microsoft.SqlServer.TransactSql.ScriptDom.dll",
        "Microsoft.SqlServer.ConnectionInfo.dll",
        "Microsoft.SqlServer.Smo.dll",
        "Microsoft.SqlServer.SmoExtended.dll",
    ):
        assembly_path = coreclr_dir / name
        if not assembly_path.is_file():
            raise ModuleLoadError(f"Required assembly not found: {assembly_path}")
        clr.AddReference(str(assembly_path))
    clr.AddReference(str(sqlclient_candidates[-1]))

    _runtime = Runtime(manifest=manifest, coreclr_dir=coreclr_dir, clr=clr)
    return _runtime
