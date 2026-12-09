# SPDX-License-Identifier: MIT OR Apache-2.0
"""Stage the files an rclone mount's VFS cache holds COMPLETE and UPLOADED, so a copy job need not download them again.

  seed.py CACHE_DIR DEST STAGE LIST USER GROUP [REMOTE]

CACHE_DIR is the mount's --cache-dir. rclone (vfs/vfscache, checked against 1.76) keeps two trees below it, both named after the
mounted remote and its root: vfs/<remote>/<path> holds the data (sparse: only the downloaded ranges are real) and
vfsMeta/<remote>/<path> one JSON object per item:

  ModTime, ATime   item times (ModTime moves to "now" on every local write)
  Size             the file's size
  Rs               [{"Pos", "Size"}]: the ranges of the data file that are present
  Fingerprint      "<size>,<modtime UTC>[,<hash>]" of the REMOTE object the item was last read from or written to
  Dirty            true from the first local write until the upload has finished

REMOTE names the mount's directory below vfs/ and vfsMeta/ (the mounted remote's name; the mount is of the remote's root, so
its paths are the bucket's; a remote the mount took from RCLONE_CONFIG_<NAME>_* variables has a directory "<name>{hash}" instead,
whose hash changes with every freshly obscured password, so such a mount cannot be named here); without it there must be exactly one directory below vfsMeta/. An item is staged only when ALL of these
hold: the JSON parses;
Dirty is false; Size > 0; Rs covers [0, Size) (never a sparse partial); the Fingerprint's size equals Size and its modtime
parses; the data file is a regular file of Size bytes; DEST has nothing at that path; and the name needs no rclone encoding
(no newline, no NUL/slash/dot look-alikes, no quote rune, valid UTF-8). After the copy the data file and the metadata are
read again; any change (a write, an eviction, a new upload) drops the staged file. The staged file gets the REMOTE object's
modtime (from the Fingerprint), so the following `rclone copy` sees it as up to date.

Nothing staged here is trusted yet: the job proves each staged file against the bucket (rclone cryptcheck) and only then
links it into DEST; a staged file that is not proven is deleted and downloaded instead.

STAGE lies inside DEST (the same file system, so a proven file is placed by a link), at a name the bucket could in theory
also use. So nothing is ever deleted there that this script did not put there: a STAGE left by an interrupted run is cleared
of exactly the paths of the previous LIST (and its then empty directories); if anything else remains, it is not ours (the
bucket holds that name) and the run is refused. The job refuses the same way when a copy creates STAGE. LIST receives the
staged paths, one per line. Everything below STAGE and LIST is owned by USER:GROUP. Exit 0 also when nothing could be staged
(no cache, no complete item); exit 1 when STAGE or LIST cannot be set up or STAGE holds what is not ours.
"""
import calendar
import grp
import json
import os
import pwd
import re
import stat
import sys

# rclone's local encoding (lib/encoder, "Base" on Linux) rewrites NUL, slash and dot names with these look-alikes and the quote rune;
# a name holding any of them is left to the download, so a staged path is the same string on disk and in rclone's file lists
ENCODED = set("␀／．‛")
GO_UTC = re.compile(r"^(\d{4})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)(?:\.(\d{1,9}))? \+0000 UTC$")
META_MAX = 1 << 20


def log(msg):
    print(f"seed: {msg}", flush=True)


def go_utc_ns(s):
    """Go's time.Time.String() of a UTC time -> nanoseconds since the epoch, or None."""
    m = GO_UTC.match(s)
    if not m:
        return None
    y, mo, d, h, mi, se, frac = m.groups()
    secs = calendar.timegm((int(y), int(mo), int(d), int(h), int(mi), int(se)))
    return secs * 1_000_000_000 + int((frac or "").ljust(9, "0") or "0")


def covered(rs, size):
    """Do the ranges cover [0, size)?"""
    end = 0
    for pos, n in sorted((int(r["Pos"]), int(r["Size"])) for r in rs):
        if pos > end:
            return False
        end = max(end, pos + n)
        if end >= size:
            return True
    return end >= size


def read_meta(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("not a regular file")
        with os.fdopen(fd, "rb", closefd=False) as f:
            raw = f.read(META_MAX + 1)
    finally:
        os.close(fd)
    if len(raw) > META_MAX:
        raise ValueError("metadata too large")
    m = json.loads(raw)
    key = (m["Dirty"], int(m["Size"]), json.dumps(m["Rs"], sort_keys=True), m["Fingerprint"], m["ModTime"])
    return m, key


def plain_name(rel):
    if "\n" in rel or "\r" in rel or any(c in ENCODED for c in rel):
        return False
    try:
        rel.encode("utf-8")
    except UnicodeEncodeError:  # undecodable bytes (surrogateescape)
        return False
    return True


def no_links_below(root, rel):
    """No existing component of root/rel's parent is a symlink (DEST is ours, but never follow a link out of it)."""
    p = root
    for part in rel.split("/")[:-1]:
        p = os.path.join(p, part)
        try:
            st = os.lstat(p)
        except FileNotFoundError:
            return True
        if not stat.S_ISDIR(st.st_mode):
            return False
    return True


def makedirs_owned(root, rel_dir, uid, gid):
    p = root
    for part in [x for x in rel_dir.split("/") if x]:
        p = os.path.join(p, part)
        try:
            os.mkdir(p, 0o700)
            os.chown(p, uid, gid)
        except FileExistsError:
            if not stat.S_ISDIR(os.lstat(p).st_mode):
                raise NotADirectoryError(p)


def copy_data(src, dst, size):
    fi = os.open(src, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        fo = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        try:
            done = 0
            while done < size:
                n = os.sendfile(fo, fi, done, min(size - done, 1 << 30))
                if n == 0:
                    break
                done += n
            if done != size or os.fstat(fo).st_size != size:
                raise OSError(f"short copy ({done} of {size} bytes)")
        finally:
            os.close(fo)
    finally:
        os.close(fi)


def main():
    cache_dir, dest, stage, list_path, user, group = sys.argv[1:7]
    remote = sys.argv[7] if len(sys.argv) > 7 and sys.argv[7] else None
    uid, gid = pwd.getpwnam(user).pw_uid, grp.getgrnam(group).gr_gid

    # STAGE: a leftover is cleared of what the previous run staged, never of anything else
    try:
        st = os.lstat(stage)
    except FileNotFoundError:
        st = None
    if st is not None:
        if not stat.S_ISDIR(st.st_mode):
            log(f"{stage} exists and is not a directory: it is not ours (does the bucket hold that name?); refusing")
            return 1
        try:
            with open(list_path, encoding="utf-8") as f:
                previous = [line.rstrip("\n") for line in f if line.strip()]
        except FileNotFoundError:
            previous = []
        for rel in previous:
            p = os.path.join(stage, rel)
            try:
                if stat.S_ISREG(os.lstat(p).st_mode):
                    os.unlink(p)
            except FileNotFoundError:
                pass
        for dirpath, _, _ in os.walk(stage, topdown=False):
            try:
                os.rmdir(dirpath)
            except OSError:
                pass
        if os.path.lexists(stage):
            log(f"{stage} holds files no run of this job staged (does the bucket hold that name?); nothing deleted; refusing")
            return 1
    os.mkdir(stage, 0o700)
    os.chown(stage, uid, gid)
    staged = []

    def write_list():
        tmp = list_path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            f.writelines(p + "\n" for p in staged)
        os.chown(tmp, uid, gid)
        os.replace(tmp, list_path)

    meta_top = os.path.join(cache_dir, "vfsMeta")
    if remote is None:
        try:
            remotes = sorted(e for e in os.listdir(meta_top) if os.path.isdir(os.path.join(meta_top, e)))
        except FileNotFoundError:
            remotes = []
        if len(remotes) != 1:
            log(f"{meta_top} holds {len(remotes)} remote directories, not exactly one, and no remote is named; nothing staged")
            write_list()
            return 0
        remote = remotes[0]
    if "/" in remote or remote in (".", ".."):
        log(f"{remote!r} is not a remote name; refusing")
        return 1
    meta_root = os.path.join(meta_top, remote)
    data_root = os.path.join(cache_dir, "vfs", remote)
    if not os.path.isdir(meta_root):
        suffixed = sorted(e for e in os.listdir(meta_top) if e.startswith(remote + "{")) if os.path.isdir(meta_top) else []
        if suffixed:
            log(f"{meta_root} does not exist, but {', '.join(suffixed)} do: the mount takes its remote from environment variables "
                "(rclone then appends a hash of its settings to the name); nothing staged")
        else:
            log(f"{meta_root} does not exist (an empty cache); nothing staged")
        write_list()
        return 0
    stage_rel = os.path.relpath(stage, dest)

    counts = {}
    nbytes = 0

    def skip(why):
        counts[why] = counts.get(why, 0) + 1

    for dirpath, dirnames, filenames in os.walk(meta_root, followlinks=False):
        for fn in filenames:
            meta_path = os.path.join(dirpath, fn)
            rel = os.path.relpath(meta_path, meta_root)
            if not plain_name(rel):
                skip("name needs encoding")
                continue
            if rel == stage_rel or rel.startswith(stage_rel + "/"):
                skip("inside the staging directory")
                continue
            try:
                m, key = read_meta(meta_path)
                size = int(m["Size"])
                if m["Dirty"] is not False:
                    skip("upload pending (Dirty)")
                    continue
                if size <= 0:
                    skip("empty")
                    continue
                if not covered(m["Rs"] or [], size):
                    skip("partial (not every range present)")
                    continue
                fp = str(m["Fingerprint"]).split(",")
                mtime = go_utc_ns(fp[1]) if len(fp) >= 2 and fp[0] == str(size) else None
                if mtime is None:
                    skip("no remote fingerprint of this size")
                    continue
                data = os.path.join(data_root, rel)
                st = os.lstat(data)
                if not stat.S_ISREG(st.st_mode) or st.st_size != size:
                    skip("data file missing or of another size")
                    continue
                if os.path.lexists(os.path.join(dest, rel)):
                    skip("already in the copy")
                    continue
                if not no_links_below(dest, rel):
                    skip("a parent in the copy is not a directory")
                    continue
                makedirs_owned(stage, os.path.dirname(rel), uid, gid)
                out = os.path.join(stage, rel)
                copy_data(data, out, size)
                st2 = os.lstat(data)
                _, key2 = read_meta(meta_path)
                if (st2.st_ino, st2.st_size, st2.st_mtime_ns) != (st.st_ino, st.st_size, st.st_mtime_ns) or key2 != key:
                    os.unlink(out)
                    skip("changed while copied")
                    continue
                os.chown(out, uid, gid)
                os.utime(out, ns=(mtime, mtime), follow_symlinks=False)
            except (OSError, ValueError, KeyError, TypeError) as e:
                skip(f"unreadable ({type(e).__name__})")
                try:
                    os.unlink(os.path.join(stage, rel))
                except OSError:
                    pass
                continue
            staged.append(rel)
            nbytes += size

    write_list()
    detail = ", ".join(f"{n} {why}" for why, n in sorted(counts.items())) or "none skipped"
    log(f"staged {len(staged)} files ({nbytes} bytes) from {meta_root}; skipped: {detail}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
