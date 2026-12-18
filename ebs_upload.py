#!/usr/bin/env python3
"""iso2cloud - upload a RAW disk image straight into a new EBS snapshot.

Uses the EBS Direct APIs (StartSnapshot -> PutSnapshotBlock -> CompleteSnapshot),
so no S3 bucket and no VM Import / 'vmimport' IAM role are needed.
All-zero blocks are skipped (EBS treats missing blocks as zeros).

Usage: ebs_upload.py <disk.raw> "<description>"
Prints progress to stderr and the new snapshot ID to stdout.
"""
import base64
import concurrent.futures as cf
import hashlib
import os
import sys
import time

import boto3

BLOCK = 512 * 1024  # EBS Direct API block size
WORKERS = 16


def main():
    path, desc = sys.argv[1], sys.argv[2]
    size = os.path.getsize(path)
    if size % BLOCK:
        sys.exit(f"{path}: size {size} is not a multiple of {BLOCK}")
    gib = (size + 2**30 - 1) // 2**30
    nblocks = size // BLOCK

    ebs = boto3.client("ebs")
    snap = ebs.start_snapshot(
        VolumeSize=gib,
        Description=desc,
        Timeout=240,
        Tags=[{"Key": "Name", "Value": "iso2cloud"}],
    )
    sid = snap["SnapshotId"]
    log(f"Started snapshot {sid} ({gib} GiB, {nblocks} blocks of 512 KiB)")

    zero = bytes(BLOCK)

    def put(idx):
        with open(path, "rb") as f:
            f.seek(idx * BLOCK)
            data = f.read(BLOCK)
        if data == zero:
            return idx, None
        digest = hashlib.sha256(data).digest()
        for attempt in range(6):
            try:
                ebs.put_snapshot_block(
                    SnapshotId=sid,
                    BlockIndex=idx,
                    BlockData=data,
                    DataLength=BLOCK,
                    Checksum=base64.b64encode(digest).decode(),
                    ChecksumAlgorithm="SHA256",
                )
                return idx, digest
            except Exception as e:  # throttling / network blips: back off and retry
                if attempt == 5:
                    raise
                time.sleep(2 ** attempt)

    digests = {}
    done = 0
    start = time.time()
    with cf.ThreadPoolExecutor(WORKERS) as pool:
        for idx, digest in pool.map(put, range(nblocks)):
            done += 1
            if digest is not None:
                digests[idx] = digest
            if done % 512 == 0 or done == nblocks:
                pct = 100 * done / nblocks
                log(f"  {pct:5.1f}%  scanned {done}/{nblocks} blocks, uploaded {len(digests)}  ({time.time() - start:.0f}s)")

    # Linear aggregate checksum: SHA-256 over the per-block digests in block order
    agg = hashlib.sha256(b"".join(digests[i] for i in sorted(digests))).digest()
    ebs.complete_snapshot(
        SnapshotId=sid,
        ChangedBlocksCount=len(digests),
        Checksum=base64.b64encode(agg).decode(),
        ChecksumAlgorithm="SHA256",
        ChecksumAggregationMethod="LINEAR",
    )
    log(f"Completed {sid}: {len(digests)} data blocks uploaded, checksum verified by EBS")
    print(sid)


def log(msg):
    print(msg, file=sys.stderr, flush=True)


if __name__ == "__main__":
    main()
