# Interoperability with Element Web

Runs a headless Meteor client against Element Web on a throwaway Synapse, and
asserts what each side can see of the other. Nothing here reaches a public
server: both containers listen on 127.0.0.1 and go away afterwards.

| File | Role |
|---|---|
| `run.sh` | Brings everything up, runs the scenarios, takes everything down |
| `up.sh` | Starts Synapse and Element Web, or removes them with `down` |
| `env.sh` | Images, ports and the working directory, each overridable |
| `browser.js` | Keeps a Chromium open and runs what `interop.py` sends it |
| `interop.py` | One Element session (`El`), one Meteor device (`Me`), waits and checks |
| `run.py` | The scenarios |

## Running

You need podman (or `ENGINE=docker`), Node, and a Chromium; `CHROMIUM` names its
executable, and by default the newest one Playwright installed is used. The build
under test is the headless binary `stack-diff` drives too; see
[its README](../stack-diff/README.md).

```sh
tool/element-interop/run.sh <headless build>
tool/element-interop/run.sh <headless build> messaging sas_own_device_meteor_asks
```

It prints a line per check and `N of M` at the end, and exits 0 only if all of
them passed. Logs and client data stay in `$WORK`.

## Scenarios

| Scenario | What has to hold |
|---|---|
| `messaging` | Encrypted messages both ways, in a room either side created; Element's room view shows them |
| `sas_other_user_meteor_asks`, `sas_other_user_element_asks` | The same emoji on both sides, and each user trusted by the other afterwards |
| `sas_own_device_meteor_asks`, `sas_own_device_element_asks` | The same emoji, Meteor's device verified, and Element seeing it cross-signed |
| `backup_by_meteor_restored_by_element` | Meteor's backup and recovery key restore a new Element session: cross-signed, old messages readable |
| `backup_by_element_restored_by_meteor` | Element's backup and recovery key restore a new Meteor device: verified, cross-signed, old messages readable |
