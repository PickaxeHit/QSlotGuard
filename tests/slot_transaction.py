#!/usr/bin/env python3
"""Multi-LU transaction integration tests. All targets are temporary files."""
import binascii
import pathlib
import struct
import subprocess
import sys
import tempfile
import uuid

BIN = str(pathlib.Path(sys.argv[1]).resolve())
SECTORS = 128
COUNT = 128
STRIDE = 128
ACTIVE = 1 << 50

def crc(data):
    return binascii.crc32(data) & 0xffffffff

def guid(n):
    return uuid.UUID(int=n).bytes_le

def make_image(sec, disk, entries):
    span = (COUNT * STRIDE + sec - 1) // sec
    first, last = 2 + span, SECTORS - 2 - span
    table = bytearray(COUNT * STRIDE)
    for i, (name, typ, attrs) in enumerate(entries):
        off = i * STRIDE
        table[off:off+16] = guid(typ)
        table[off+16:off+32] = guid(1000 + disk*100 + i)
        struct.pack_into("<QQQ", table, off+32, first+i*2, first+i*2+1, attrs)
        label = name.encode("utf-16le")
        table[off+56:off+56+len(label)] = label
    def header(lba, other, entry_lba):
        h = bytearray(sec)
        struct.pack_into("<8sIIIIQQQQ16sQIII", h, 0, b"EFI PART", 0x10000, 92, 0, 0,
                         lba, other, first, last, guid(100+disk),
                         entry_lba, COUNT, STRIDE, crc(table))
        struct.pack_into("<I", h, 16, crc(h[:92]))
        return h
    image = bytearray(sec*SECTORS)
    image[510:512] = b"\x55\xaa"
    image[first*sec:(last+1)*sec] = b"\x5a"*((last-first+1)*sec)
    end = SECTORS-1-span
    image[sec:2*sec] = header(1, SECTORS-1, 2)
    image[2*sec:2*sec+len(table)] = table
    image[end*sec:end*sec+len(table)] = table
    image[-sec:] = header(SECTORS-1, 1, end)
    return bytes(image)

def read_parts(data, sec):
    result = {}
    for i in range(COUNT):
        e = data[2*sec+i*STRIDE:2*sec+(i+1)*STRIDE]
        if e[:16] == bytes(16):
            continue
        name = e[56:128].decode("utf-16le").rstrip("\x00")
        result[name] = (e[:16], struct.unpack_from("<Q", e, 48)[0], e[16:48], e[56:])
    return result

def run(*args, rc=0, match=None):
    p = subprocess.run([BIN, *map(str,args), *(["-w"] if args[0] in ("switch-images","rollback-images","mark-image") else [])], capture_output=True, text=True)
    out = p.stdout + p.stderr
    assert p.returncode == rc and (match is None or match in out), (args,p.returncode,out)
    return out

def fixtures(root, sec):
    paths = [root/"lun0.img",root/"lun4.img"]
    orig = [
        make_image(sec,0,[("boot_a",1,0x1077000000000001),("boot_b",2,0x1072000000000002),
                          ("firmware_a",3,0x10c4000000000000),("shared_a",6,0x1004000000000000)]),
        make_image(sec,1,[("firmware_b",4,0x10c0000000000000),("shared_b",6,0x1000000000000000),
                          ("data",5,0),("unused_a",7,0),("unused_b",8,0)])
    ]
    for path,data in zip(paths,orig):
        path.write_bytes(data)
    return paths,orig

def switch(paths, sec, journal, target, stop=None, rc=0, match=None):
    args = ["switch-images",target,"--sector-size",sec,"--journal",journal]
    if stop is not None:
        args += ["--stop-after",stop]
    return run(*args,*paths,rc=rc,match=match)

def assert_metadata_only(orig, after, sec):
    for old,new in zip(orig,after):
        first,last = struct.unpack_from("<QQ",old,sec+40)
        assert old[:sec] == new[:sec]
        assert old[first*sec:(last+1)*sec] == new[first*sec:(last+1)*sec]
        p,q = read_parts(old,sec),read_parts(new,sec)
        assert p.keys() == q.keys()
        for name in p:
            assert p[name][2:] == q[name][2:]

def merged(data,sec):
    return {k:v for d in data for k,v in read_parts(d,sec).items()}

for sec in (512,4096):
    with tempfile.TemporaryDirectory(prefix="qsg-txn-") as td:
        root = pathlib.Path(td)
        paths,orig = fixtures(root,sec)
        journal = root/"switch.qsg"
        switch(paths,sec,journal,"b",match="Image transaction complete")
        b = [p.read_bytes() for p in paths]
        assert_metadata_only(orig,b,sec)
        bp = merged(b,sec)
        assert bp["boot_a"][:2] == (guid(2),0x1072000000000001)
        assert bp["boot_b"][:2] == (guid(1),0x103f000000000002)
        assert bp["firmware_a"][:2] == (guid(4),0x10c0000000000000)
        assert bp["firmware_b"][:2] == (guid(3),0x10c4000000000000)
        assert bp["shared_a"][:2] == (guid(6),0x1000000000000000)
        assert bp["shared_b"][:2] == (guid(6),0x1004000000000000)
        assert bp["unused_a"][:2] == (guid(7),0)
        assert bp["unused_b"][:2] == (guid(8),0)
        run("verify","--sector-size",sec,*paths,match="CRC and entries OK")
        switch(paths,sec,root/"noop.qsg","b",match="No image changes needed")
        assert not (root/"noop.qsg").exists()
        assert [p.read_bytes() for p in paths] == b
        switch(paths,sec,root/"back.qsg","a",match="Image transaction complete")
        a = [p.read_bytes() for p in paths]
        assert_metadata_only(orig,a,sec)
        ap = merged(a,sec)
        assert ap["boot_a"][:2] == (guid(1),0x103f000000000001)
        assert ap["boot_b"][:2] == (guid(2),0x103a000000000002)
        for name in ("firmware_a","firmware_b","shared_a","shared_b"):
            assert ap[name] == merged(orig,sec)[name]
        run("rollback-images",root/"back.qsg",*paths,match="Image rollback complete")
        assert [p.read_bytes() for p in paths] == b
        run("rollback-images",journal,*paths,match="Image rollback complete")
        assert [p.read_bytes() for p in paths] == orig
        print(f"PASS {sec} A-B-A, idempotence and rollback")
        for stop in range(9):
            journal = root/f"stop-{stop}.qsg"
            switch(paths,sec,journal,"b",stop=stop,rc=1,match="InjectedStop")
            assert journal.exists()
            run("rollback-images",journal,*paths,match="Image rollback complete")
            assert [p.read_bytes() for p in paths] == orig
            print(f"PASS {sec} interrupted checkpoint {stop}")
        journal = root/"corrupt.qsg"
        switch(paths,sec,journal,"b",stop=1,rc=1,match="InjectedStop")
        state = [p.read_bytes() for p in paths]
        raw = journal.read_bytes()
        journal.write_bytes(raw[:-1]+bytes([raw[-1]^1]))
        run("rollback-images",journal,*paths,rc=1,match="BadJournalDigest")
        assert [p.read_bytes() for p in paths] == state
        journal.write_bytes(raw)
        run("rollback-images",journal,*paths[::-1],rc=1,match="ImageIdentityMismatch")
        assert [p.read_bytes() for p in paths] == state
        run("rollback-images",journal,*paths,match="Image rollback complete")
        print(f"PASS {sec} damaged journal and wrong identity")
        # Refuse pre-existing journal without changing any image.
        switch(paths,sec,journal,"b",rc=1,match="JournalCreateFailed")
        assert [p.read_bytes() for p in paths] == orig
        # Unrecognized bytes are refused, including partial metadata writes.
        journal = root/"unknown.qsg"
        switch(paths,sec,journal,"b",stop=1,rc=1,match="InjectedStop")
        data = bytearray(paths[0].read_bytes())
        data[2*sec+48] ^= 0x80
        paths[0].write_bytes(data)
        state = [p.read_bytes() for p in paths]
        run("rollback-images",journal,*paths,rc=1,match="UnrecognizedImageState")
        assert [p.read_bytes() for p in paths] == state
        print(f"PASS {sec} existing journal and unknown metadata refused")
        # A corrupt later LU is detected before any earlier LU is changed.
        paths,orig = fixtures(root,sec)
        data = bytearray(orig[1]); data[sec+16] ^= 1; paths[1].write_bytes(data)
        switch(paths,sec,root/"preflight.qsg","b",rc=1,match="GptNeedsAttention")
        assert paths[0].read_bytes() == orig[0] and paths[1].read_bytes() == data
        assert not (root/"preflight.qsg").exists()
        run("switch-images","b","--sector-size",sec,"--journal",root/"device.qsg","/dev/null",rc=1,match="NotRegularImage")
        link = root/"symlink.img"
        link.symlink_to(paths[0])
        run("switch-images","b","--sector-size",sec,"--journal",root/"symlink.qsg",link,rc=1,match="OpenFailed")
        print(f"PASS {sec} all-LU preflight and non-regular/symlink targets rejected")
print("All multi-image transaction tests passed")

# A one-byte regular file emulates bBootLunEn; the same v2 journal and
# sequencing are used by the live path.
for sec in (512,4096):
    with tempfile.TemporaryDirectory(prefix="qsg-boot-txn-") as td:
        root = pathlib.Path(td)
        paths,orig = fixtures(root,sec)
        boot = root/"boot-lun"
        boot.write_bytes(b"1")
        def combined(target,journal,stop=None,rc=0,match=None):
            args = ["switch-images",target,"--sector-size",sec,"--journal",journal,"--boot-state",boot]
            if stop is not None:
                args += ["--stop-after",stop]
            return run(*args,*paths,rc=rc,match=match)
        def undo(journal,rc=0,match="GPT and Boot LU rollback complete"):
            return run("rollback-images",journal,"--boot-state",boot,*paths,rc=rc,match=match)
        journal = root/"combined.qsg"
        combined("b",journal,match="GPT and Boot LU transaction complete")
        b = [p.read_bytes() for p in paths]
        assert boot.read_bytes() == b"2"
        assert_metadata_only(orig,b,sec)
        assert merged(b,sec)["boot_b"][1] & ACTIVE
        combined("b",root/"noop.qsg",match="No image changes needed")
        assert not (root/"noop.qsg").exists()
        combined("a",root/"return.qsg",match="GPT and Boot LU transaction complete")
        assert boot.read_bytes() == b"1"
        undo(root/"return.qsg")
        assert boot.read_bytes() == b"2"
        assert [p.read_bytes() for p in paths] == b
        undo(journal)
        assert boot.read_bytes() == b"1"
        assert [p.read_bytes() for p in paths] == orig
        print(f"PASS {sec} combined A-B-A, idempotence and rollback")
        for stop in range(10):
            journal = root/f"combined-stop-{stop}.qsg"
            combined("b",journal,stop=stop,rc=1,match="InjectedStop")
            assert boot.read_bytes() == (b"2" if stop == 9 else b"1")
            undo(journal)
            assert boot.read_bytes() == b"1"
            assert [p.read_bytes() for p in paths] == orig
            print(f"PASS {sec} combined checkpoint {stop}")
        boot.write_bytes(b"2")
        combined("b",root/"mismatch.qsg",rc=1,match="BootLunActiveMismatch")
        assert [p.read_bytes() for p in paths] == orig
        assert not (root/"mismatch.qsg").exists()
        boot.write_bytes(b"1")
        journal = root/"wrong-boot.qsg"
        combined("b",journal,stop=9,rc=1,match="InjectedStop")
        state = [p.read_bytes() for p in paths]
        other = root/"other-boot"
        other.write_bytes(b"2")
        run("rollback-images",journal,"--boot-state",other,*paths,rc=1,match="BootIdentityMismatch")
        assert [p.read_bytes() for p in paths] == state
        undo(journal)
        print(f"PASS {sec} Boot LU mismatch and identity refusal")
print("All combined GPT + Boot LU transaction tests passed")

# Mark the booted slot only; no Type GUID, retry or Boot LU change.
for sec in (512,4096):
    with tempfile.TemporaryDirectory(prefix="qsg-mark-") as td:
        root = pathlib.Path(td)
        paths,orig = fixtures(root,sec)
        boot = root/"boot-lun"
        boot.write_bytes(b"1")
        run("switch-images","b","--sector-size",sec,"--journal",root/"switch.qsg","--boot-state",boot,*paths)
        before = [p.read_bytes() for p in paths]
        def mark(target,name,rc=0,match=None):
            return run("mark-image",target,"--sector-size",sec,"--journal",root/name,"--boot-state",boot,*paths,rc=rc,match=match)
        mark("a","wrong.qsg",rc=1,match="RunningSlotNotActive")
        assert not (root/"wrong.qsg").exists()
        assert [p.read_bytes() for p in paths] == before
        mark("b","mark.qsg",match="Running slot marked successful")
        after = [p.read_bytes() for p in paths]
        assert_metadata_only(before,after,sec)
        expected = merged(before,sec)
        p = expected["boot_b"]
        expected["boot_b"] = (p[0], p[1] | (1<<54), *p[2:])
        assert merged(after,sec) == expected
        assert boot.read_bytes() == b"2"
        mark("b","noop.qsg",match="already successful")
        assert not (root/"noop.qsg").exists()
        run("rollback-images",root/"mark.qsg","--boot-state",boot,*paths)
        assert [p.read_bytes() for p in paths] == before
        assert boot.read_bytes() == b"2"
        print(f"PASS {sec} mark current slot, preserve metadata, idempotence and rollback")

# Real flock contention on temporary regular images uses the same acquisition
# helper as UFS. Hold the second LU so preflight has already locked the first.
import fcntl
import time
with tempfile.TemporaryDirectory(prefix="qsg-lock-") as td:
    root = pathlib.Path(td)
    paths,orig = fixtures(root,512)
    journal = root/"retry.qsg"
    with paths[1].open("rb") as holder:
        fcntl.flock(holder, fcntl.LOCK_SH)
        start = time.monotonic()
        proc = subprocess.Popen([BIN,"-w","switch-images","b","--sector-size","512","--journal",str(journal),*map(str,paths)],
                                stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        try:
            time.sleep(0.5)
            assert proc.poll() is None
            assert not journal.exists()
            assert [p.read_bytes() for p in paths] == orig
            fcntl.flock(holder, fcntl.LOCK_UN)
            out,err = proc.communicate(timeout=15)
            assert proc.returncode == 0 and "lock busy (errno=11)" in err, (out,err)
            assert "Image transaction complete" in out
            assert time.monotonic()-start >= 0.5
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.communicate()
    run("rollback-images",journal,*paths)
    assert [p.read_bytes() for p in paths] == orig
    print("PASS lock retry after shared holder releases second LU")
    journal = root/"timeout.qsg"
    with paths[1].open("rb") as holder:
        fcntl.flock(holder, fcntl.LOCK_SH)
        start = time.monotonic()
        proc = subprocess.run([BIN,"-w","switch-images","b","--sector-size","512","--journal",str(journal),*map(str,paths)],
                              capture_output=True,text=True,timeout=16)
        elapsed = time.monotonic()-start
        assert proc.returncode == 1 and "LockTimeout" in proc.stderr and str(paths[1]) in proc.stderr, proc.stderr
        assert 9.5 <= elapsed < 16, elapsed
        assert not journal.exists()
        assert [p.read_bytes() for p in paths] == orig
        # Earlier LU lock released after failure.
        with paths[0].open("rb") as first:
            fcntl.flock(first, fcntl.LOCK_EX | fcntl.LOCK_NB)
    print(f"PASS lock timeout without any writes ({elapsed:.2f}s)")

# Deliver actual termination signals after the first successful metadata
# pwrite, rather than racing a very fast transaction from another process.
import os
import signal
import shutil
with tempfile.TemporaryDirectory(prefix="qsg-signal-") as td:
    root = pathlib.Path(td)
    hook = root/"signal_inject.so"
    source = pathlib.Path(__file__).with_name("signal_inject.c")
    cc = shutil.which("cc")
    zig = shutil.which("zig") or str(pathlib.Path.home()/".local/bin/zig")
    compiler = [cc] if cc else [zig,"cc"]
    subprocess.run([*compiler,"-shared","-fPIC","-O2",str(source),"-o",str(hook),"-ldl"],check=True)
    paths,orig = fixtures(root,512)
    boot = root/"boot-lun"
    boot.write_bytes(b"1")
    def combined_args(journal):
        return ["switch-images","b","--sector-size","512","--journal",journal,"--boot-state",boot,*paths]
    def rollback_args(journal):
        return ["rollback-images",journal,"--boot-state",boot,*paths]
    def inject(args, sig):
        env = dict(os.environ, LD_PRELOAD=str(hook), QSG_TEST_SIGNAL_IMAGE=str(paths[0]), QSG_TEST_SIGNAL=str(int(sig)))
        p = subprocess.run([BIN,"-w",*map(str,args)],env=env,capture_output=True,text=True,timeout=20)
        assert p.returncode == -int(sig), (p.returncode,p.stdout,p.stderr)
        assert "TEST_SIGNAL_PENDING_AFTER_PWRITE" in p.stderr, p.stderr
        return p.stdout
    # Obtain reference bytes from an ordinary transaction, then restore.
    baseline = root/"baseline.qsg"
    run(*combined_args(baseline))
    target = [p.read_bytes() for p in paths]
    run(*rollback_args(baseline))
    for sig in (signal.SIGTERM,signal.SIGINT,signal.SIGHUP,signal.SIGQUIT,signal.SIGPIPE):
        journal = root/f"signal-{int(sig)}.qsg"
        assert "GPT and Boot LU transaction complete" in inject(combined_args(journal),sig)
        assert [p.read_bytes() for p in paths] == target
        assert boot.read_bytes() == b"2"
        assert "GPT and Boot LU rollback complete" in inject(rollback_args(journal),sig)
        assert [p.read_bytes() for p in paths] == orig
        assert boot.read_bytes() == b"1"
        print(f"PASS {sig.name} pending until switch and rollback finish")
    journal = root/"before-commit.qsg"
    with paths[1].open("rb") as holder:
        fcntl.flock(holder, fcntl.LOCK_SH)
        p = subprocess.Popen([BIN,"-w",*map(str,combined_args(journal))],stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
        try:
            time.sleep(0.5)
            p.terminate()
            p.communicate(timeout=5)
            assert p.returncode == -signal.SIGTERM
            assert not journal.exists()
            assert [x.read_bytes() for x in paths] == orig
            assert boot.read_bytes() == b"1"
        finally:
            if p.poll() is None:
                p.kill()
                p.communicate()
    print("PASS SIGTERM cancels preflight before any writes")
    journal = root/"mark-switch.qsg"
    run(*combined_args(journal))
    mark = root/"mark-signal.qsg"
    before = merged([p.read_bytes() for p in paths],512)
    assert "Running slot marked successful" in inject(["mark-image","b","--sector-size","512","--journal",mark,"--boot-state",boot,*paths],signal.SIGTERM)
    p = before["boot_b"]
    before["boot_b"] = (p[0],p[1] | (1<<54),*p[2:])
    assert merged([p.read_bytes() for p in paths],512) == before
    assert boot.read_bytes() == b"2"
    print("PASS SIGTERM pending until mark finishes")

# Public interface must never modify image metadata without explicit -w.
with tempfile.TemporaryDirectory(prefix="qsg-cli-") as td:
    root = pathlib.Path(td)
    paths,orig = fixtures(root,4096)
    boot = root/"boot-lun"
    boot.write_bytes(b"1")
    journal = root/"preview.qsg"
    args = ["switch-images","b","--sector-size","4096","--journal",journal,"--boot-state",boot,*paths]
    def raw(*argv, rc=0, match=None):
        p = subprocess.run([BIN,*map(str,argv)],capture_output=True,text=True)
        assert p.returncode == rc and (match is None or match in p.stdout+p.stderr), (argv,p.returncode,p.stdout,p.stderr)
    raw(*args,match="PREVIEW ONLY")
    assert not journal.exists() and boot.read_bytes() == b"1"
    assert [p.read_bytes() for p in paths] == orig
    raw("--write",*args,match="transaction complete")
    after = [p.read_bytes() for p in paths]
    mark = root/"mark-preview.qsg"
    raw("mark-image","b","--sector-size","4096","--journal",mark,"--boot-state",boot,*paths,match="PREVIEW ONLY")
    raw("rollback-images",journal,"--boot-state",boot,*paths,match="no writes performed")
    assert not mark.exists() and boot.read_bytes() == b"2"
    assert [p.read_bytes() for p in paths] == after
    raw("rollback-images",journal,"--boot-state",boot,*paths,"-w",match="rollback complete")
    assert [p.read_bytes() for p in paths] == orig and boot.read_bytes() == b"1"
    raw("-w","current",rc=1,match="InvalidArguments")
    raw("set-active","b","--apply","--journal",root/"old.qsg","--experimental",rc=1,match="InvalidArguments")
    print("PASS CLI preview default, explicit write gate, and legacy write flag rejection")

# The long spelling is explicit; reject the ambiguous old alias before discovery.
assert "mark-successful" in run("--help")
run("mark",rc=1,match="InvalidArguments")
run("mark","-w",rc=1,match="InvalidArguments")
print("PASS explicit mark-successful CLI spelling")

# Reactivation follows the bootloader's set_active policy, even if the target
# is already active. Successful is cleared; GUIDs and Boot LU stay unchanged.
for sec in (512,4096):
    with tempfile.TemporaryDirectory(prefix="qsg-reactivate-") as td:
        root = pathlib.Path(td)
        paths,orig = fixtures(root,sec)
        boot = root/"boot-lun"
        boot.write_bytes(b"1")
        def activate(target,journal):
            return run("switch-images",target,"--sector-size",sec,"--journal",journal,"--boot-state",boot,*paths)
        def undo(journal):
            return run("rollback-images",journal,"--boot-state",boot,*paths)
        activate("b",root/"switch.qsg")
        run("mark-image","b","--sector-size",sec,"--journal",root/"mark.qsg","--boot-state",boot,*paths)
        before = [p.read_bytes() for p in paths]
        expected = merged(before,sec)
        old = expected["boot_b"]
        assert old[1] & (1<<54)
        expected["boot_b"] = (old[0],(old[1] & ~(0xff<<48)) | (0x3f<<48),*old[2:])
        journal = root/"reactivate.qsg"
        activate("b",journal)
        after = [p.read_bytes() for p in paths]
        assert merged(after,sec) == expected
        assert_metadata_only(before,after,sec)
        assert boot.read_bytes() == b"2"
        assert journal.exists()
        activate("b",root/"noop.qsg")
        assert not (root/"noop.qsg").exists()
        undo(journal)
        assert [p.read_bytes() for p in paths] == before
        assert boot.read_bytes() == b"2"
        print(f"PASS {sec} active slot reinitialization and rollback")
for cmd in ("-m","mark-successful"):
    for target in ("a","b"):
        run(cmd,target,rc=1,match="InvalidArguments")
        run(cmd,target,"-w",rc=1,match="InvalidArguments")
print("PASS successful-boot command argument validation")
