# bash-tools

A single registry for personal Bash tools. The Git repository lives at the
root. Each tool is self-contained and exposes its commands as separate files.

## Usage

```bash
./bash-tools.sh killport 8000
./bash-tools.sh mariadb dbs
./bash-tools.sh webdeploy relay profile.json
./bash-tools.sh --help
./bash-tools.sh mariadb --help
```

The short form runs `commands/main.sh` and passes all arguments through:
`bash-tools.sh killport 8000`. If the first argument after the tool matches a
command file, the registry runs that command instead. Each tool also has a
direct launcher, for example `killport/killport.exec.sh 8000`.

General and per-tool help show descriptions and commands in color in a
terminal. Set `NO_COLOR=1` or `CLICOLOR=0` to disable colors.

## Layout

```text
_base/bashtools.sh                 shared colors, help, metadata, and dispatch
bash-tools.sh                      registry entry point
<tool>/
  <tool>.exec.sh                   tool metadata and launcher; loads _base
  commands/<command>.sh            command entry point
  tests/                           tool-specific tests
  dependencies/                    installation command lists
```

`main.sh` is the default command. Tool and command IDs match their directory
and file names. Use lowercase kebab-case IDs. Each command has its own `.sh`
file. Metadata is stored in Bash comments and read without evaluating scripts:

```bash
#@name: Kill Port
#@description: Find and stop processes listening on a port.
#@meta: category=system
#@meta: system-impact=high
```

Command scripts use the same syntax, usually with `#@description: ...`. A
metadata key can use `:` or `=`, and repeated keys such as `#@meta:` are kept
and shown in the tool help.

## Dependencies

Files named `dependencies/<tool>.dependencies.<language>.txt` contain
installation commands, one per line. They are instructions to review and run
explicitly; the registry does not execute them. Prefer userland installations
when they fit.

The current lists target Debian/Ubuntu. For another platform, add a platform
suffix, for example `killport.dependencies.bash.arch.txt`, and keep each
platform's Bash commands in its own file. Use the corresponding language name
for Python, Rust, or other dependency commands.

## Help

`bash-tools.sh --help` reads tool names and descriptions from each launcher.
`bash-tools.sh <tool> --help` shows the tool metadata and descriptions read
from command comments.
