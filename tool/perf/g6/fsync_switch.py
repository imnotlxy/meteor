#!/usr/bin/env python3
"""fsync_switch.py <checkout>: lets G6_NO_FSYNC=1 turn durable commits into
normal ones, for fsync_ab.sh. For a throwaway checkout, not for the product."""
import sys

path = sys.argv[1] + "/native/meteor-store/src/writer.rs"
source = open(path).read()
durable = """        self.set_synchronous(Synchronous::Full)?;
        run_durable(&self.connection, work)"""
switched = """        self.set_synchronous(if std::env::var_os("G6_NO_FSYNC").is_some() { Synchronous::Normal } else { Synchronous::Full })?;
        run_durable(&self.connection, work)"""
assert durable in source
open(path, "w").write(source.replace(durable, switched))
