#!/usr/bin/env python3
"""Integration tests use only temporary regular files; no real GPT is modified."""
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

def crc(data):
    return binascii.crc32(data) & 0xffffffff

def make_image(sec):
    span = (COUNT * STRIDE + sec - 1) // sec
    first, last = 2 + span, SECTORS - 2 - span
    table = bytearray(COUNT * STRIDE)
    table[:16] = uuid.UUID("11111111-2222-3333-4444-555555555555").bytes_le
    table[16:32] = uuid.UUID("aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee").bytes_le
    struct.pack_into("<QQQ", table, 32, first, last, 0)
    table[56:64] = "data".encode("utf-16le")
    def header(lba, other, entries):
        h = bytearray(sec)
        struct.pack_into("<8sIIIIQQQQ16sQIII", h, 0, b"EFI PART", 0x10000, 92, 0, 0,
                         lba, other, first, last,
                         uuid.UUID("01234567-89ab-cdef-0123-456789abcdef").bytes_le,
                         entries, COUNT, STRIDE, crc(table))
        struct.pack_into("<I", h, 16, crc(h[:92]))
        return h
    image = bytearray(sec * SECTORS)
    image[510:512] = b"\x55\xaa"
    image[first*sec:(last+1)*sec] = b"\xa5" * ((last-first+1)*sec)
    image[sec:2*sec] = header(1, SECTORS-1, 2)
    image[2*sec:2*sec+len(table)] = table
    backup_table = SECTORS - 1 - span
    image[backup_table*sec:backup_table*sec+len(table)] = table
    image[-sec:] = header(SECTORS-1, 1, backup_table)
    return image, backup_table, first, last

def invoke(command, sec, path, expected_rc, expected_text):
    p = subprocess.run([BIN, command, "--sector-size", str(sec), str(path), *(["--write"] if command == "repair-image" else [])],
                       capture_output=True, text=True)
    output = p.stdout + p.stderr
    assert p.returncode == expected_rc, (command, p.returncode, output)
    assert expected_text in output, (command, expected_text, output)
    return output

def case(root, sec, name):
    original, backup_table, first, last = make_image(sec)
    data = bytearray(original)
    if name == "primary-header":
        data[sec + 16] ^= 1
    elif name == "backup-header":
        data[-sec + 16] ^= 1
    elif name == "primary-entries":
        data[2*sec + 48] ^= 1
    elif name == "backup-entries":
        data[backup_table*sec + 48] ^= 1
    elif name == "both-invalid":
        data[sec + 16] ^= 1
        data[-sec + 16] ^= 1
    elif name == "conflict":
        # A different valid backup table and matching CRCs, not random corruption.
        data[backup_table*sec + 48] ^= 1
        struct.pack_into("<I", data, len(data)-sec+88,
                         crc(data[backup_table*sec:backup_table*sec+COUNT*STRIDE]))
        struct.pack_into("<I", data, len(data)-sec+16, 0)
        struct.pack_into("<I", data, len(data)-sec+16, crc(data[-sec:-sec+92]))
    elif name == "backup-overlap":
        # Valid header CRC but illegal entries LBA inside usable space.
        struct.pack_into("<Q", data, len(data)-sec+72, last)
        struct.pack_into("<I", data, len(data)-sec+16, 0)
        struct.pack_into("<I", data, len(data)-sec+16, crc(data[-sec:-sec+92]))
    elif name == "unsupported":
        struct.pack_into("<I", data, sec+8, 0x20000)
        struct.pack_into("<I", data, sec+16, 0)
        struct.pack_into("<I", data, sec+16, crc(data[sec:sec+92]))
    elif name != "healthy":
        raise AssertionError(name)
    path = root / f"{sec}-{name}.img"
    path.write_bytes(data)
    if name == "healthy":
        invoke("repair", sec, path, 0, "healthy")
        invoke("repair-image", sec, path, 0, "No repair needed")
        assert path.read_bytes() == data
    elif name in ("both-invalid", "conflict", "unsupported"):
        reason = {"both-invalid":"NoValidGpt", "conflict":"ConflictingGptCopies",
                  "unsupported":"UnsupportedHeader"}[name]
        invoke("repair", sec, path, 1, reason)
        assert path.read_bytes() == data
        invoke("repair-image", sec, path, 1, reason)
        assert path.read_bytes() == data
    else:
        reason = "primary_bad" if name.startswith("primary") else "backup_bad"
        invoke("repair", sec, path, 1, reason)
        assert path.read_bytes() == data
        invoke("repair-image", sec, path, 0, "both GPT copies verified")
        assert path.read_bytes() == original, (sec, name, "unexpected data changes")
        invoke("repair-image", sec, path, 0, "No repair needed")
        invoke("verify", sec, path, 0, "CRC and entries OK")
    print(f"PASS {sec} {name}")

with tempfile.TemporaryDirectory(prefix="qsg-gpt-") as td:
    root = pathlib.Path(td)
    for sec in (512, 4096):
        for name in ("healthy", "primary-header", "backup-header", "primary-entries",
                     "backup-entries", "backup-overlap", "both-invalid", "conflict",
                     "unsupported"):
            case(root, sec, name)
    invoke("repair-image", 512, "/dev/null", 1, "NotRegularImage")
    print("PASS non-regular target rejected")
print("19 GPT recovery integration cases passed")
