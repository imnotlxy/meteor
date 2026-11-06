# Upgrade check

`generate.py` runs a workload with an SDK-based build and keeps its data
directory, which is how `native/meteor-matrix/tests/fixtures/sdk-0.18` came to
be. `check.py` runs the same workload and then starts this build on what it
left behind, against the same server, judging what a user would notice.

    python3 tool/upgrade-check/check.py --baseline <sdk-based headless> \
        --build <this build's headless> --homeserver <url> \
        --registration-token <token> --out <dir> \
        [--crash-at import.rooms.after] [--cold-start]

Right after the first answer it takes the server away and looks at the rooms
for the first time, without going back through anything: all of the old history
has to show. `--cold-start` has the server refuse the position the import goes
on from, the way one that forgot the connection does.

`--crash-at` takes a crash point of `meteor-faults` and needs a build with the
`crash-points` feature. Both tools go away with the import, see
`native/meteor-matrix/src/import/mod.rs`.
