#!/usr/bin/env python3
"""Check that a release published on GitHub is complete and consistent.

    verify_release.py [version] [--config FILE] [--repo owner/name] [--tap owner/name] [--keep DIR]

What is checked comes from .release.toml at the repository root (see --help-config):
the GitHub release and its files, their checksums, the version in the code at the tag,
the Release workflow run, and each distribution channel the file names (Homebrew).

Reads only: nothing is installed and nothing on GitHub is changed. Needs the GitHub CLI (gh), signed in.
Prints one line per check (PASS, FAIL, WARN, SKIP) and a summary; exits 1 when any check failed.
"""
import argparse
import hashlib
import json
import os
import platform
import re
import subprocess
import sys
import tarfile
import tempfile

CONFIG_HELP = """\
.release.toml, read from the repository root (or --config):

    name = "tool"                      # used in file names; default: the repository's name
    repo = "owner/name"                # default: the repository gh sees in this directory
    tag_prefix = "v"
    version_file = "Cargo.toml"        # with version_pattern: the version in the code at the tag
    version_pattern = 'version = "{version}"'
    release_workflow = "release.yml"

    [release]
    archive = "tool-{version}.tar.gz"                 # the main file of the release
    checksum = "tool-{version}.tar.gz.sha256"         # holds the archive's SHA-256 as its first word
    assets = ["tool-{version}.pkg"]                   # other files the release must have
    archive_contains = ["tool-{version}/bin/tool"]    # paths the archive must hold
    required_steps = ["Publish"]                      # workflow steps that must have run, not been skipped

    [homebrew]                         # leave the section out when there is no tap
    tap = "owner/homebrew-tap"
    formula = "tool"                   # default: name
    source = "packaging/tool.rb"       # the formula's source in the repository, if it has one
    bottles = true                     # the release carries a bottle and the formula a bottle block
    bottle_tag = "arm64_sonoma"        # the label the bottle should have (the oldest macOS supported)
    any_skip_relocation = true         # the bottle block must say cellar: :any_skip_relocation
    binaries = ["tool"]                # files in the bottle's bin/
    version_binary = "tool"            # run with --version from the bottle; must print the version
    codesign = true                    # the bottle's binaries must pass codesign --verify
    job = "Homebrew"                   # part of the workflow job's name
    publish_step = "Push the formula"  # the step that is skipped when the tap token is missing
    prereleases = false                # pre-releases are not published to the tap

{version} stands for the version, {name} for the name, {tag} for the tag.
"""

results = []


def report(status, name, detail=""):
    results.append(status)
    print(f"{status:<4} {name}" + (f": {detail}" if detail else ""))


def check(ok, name, good="", bad=""):
    report("PASS" if ok else "FAIL", name, good if ok else bad)
    return ok


def run(*args, binary=False):
    """Run a command; return (ok, output)."""
    try:
        p = subprocess.run(list(args), capture_output=True)
    except FileNotFoundError:
        return False, f"{args[0]}: not installed"
    out = p.stdout if binary else p.stdout.decode(errors="replace")
    return p.returncode == 0, (out if p.returncode == 0 else p.stderr.decode(errors="replace").strip())


def gh(*args, binary=False):
    return run("gh", *args, binary=binary)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


# ---- configuration ---------------------------------------------------------------------------

def parse_toml(text):
    """TOML, by tomllib where Python has it (3.11+), else the small subset .release.toml uses:
    [sections], strings in either quote, booleans, integers and one-line arrays of strings."""
    try:
        import tomllib
        return tomllib.loads(text)
    except ModuleNotFoundError:
        pass
    data = {}
    table = data
    string = r'"((?:[^"\\]|\\.)*)"|\'([^\']*)\''

    def value(raw):
        raw = raw.strip()
        m = re.match(string, raw)
        if m:
            return m.group(1).replace('\\"', '"').replace("\\\\", "\\") if m.group(1) is not None else m.group(2)
        if raw.startswith("["):
            return [a or b for a, b in re.findall(string, raw)]
        word = raw.split("#")[0].strip()
        if word in ("true", "false"):
            return word == "true"
        try:
            return int(word)
        except ValueError:
            return word

    for line in text.splitlines():
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        m = re.match(r"\[([A-Za-z0-9_.-]+)\]", line)
        if m:
            table = data.setdefault(m.group(1), {})
            continue
        if "=" in line:
            key, raw = line.split("=", 1)
            table[key.strip()] = value(raw)
    return data


def load_config(path):
    if not os.path.isfile(path):
        return {}
    with open(path, encoding="utf-8") as f:
        return parse_toml(f.read())


def version_in(text, pattern):
    """The version in a file, found by the text around it (the pattern holds {version})."""
    pre, _, suf = pattern.partition("{version}")
    for line in text.splitlines():
        rest = line
        if pre:
            i = line.find(pre)
            if i < 0:
                continue
            rest = line[i + len(pre):]
        if suf:
            j = rest.find(suf)
            if j < 0:
                continue
            rest = rest[:j]
        if rest[:1].isdigit():
            return rest.strip()
    return None


# ---- checks ----------------------------------------------------------------------------------

class Release:
    """What every check needs to know about the release under test."""

    def __init__(self, conf, repo, name):
        self.conf, self.repo, self.name = conf, repo, name
        self.prefix = conf.get("tag_prefix", "v")
        self.tag = self.version = self.base = self.work = None
        self.assets, self.prerelease, self.archive_sha = {}, False, None

    def fill(self, template):
        return template.replace("{version}", self.version).replace("{name}", self.name).replace("{tag}", self.tag)


def check_release(r, wanted_version, keep):
    """The GitHub release: it exists, is published, has its files, and they match their checksum."""
    print("== release")
    fields = "tagName,isDraft,isPrerelease,assets,publishedAt"
    if wanted_version:
        v = wanted_version[len(r.prefix):] if wanted_version.startswith(r.prefix) else wanted_version
        ok, out = gh("release", "view", r.prefix + v, "--repo", r.repo, "--json", fields)
    else:
        ok, out = gh("release", "view", "--repo", r.repo, "--json", fields)
    if not ok:
        report("FAIL", "release exists", out)
        return False
    rel = json.loads(out)
    r.tag = rel["tagName"]
    r.version = r.tag[len(r.prefix):] if r.tag.startswith(r.prefix) else r.tag
    r.base = f"https://github.com/{r.repo}/releases/download/{r.tag}"
    r.assets = {x["name"]: x for x in rel["assets"]}
    report("PASS", "release exists", f"{r.tag}, published {(rel.get('publishedAt') or '?')[:10]}")
    check(not rel["isDraft"], "release is published", bad="it is still a draft, so its files cannot be downloaded")
    r.prerelease = rel["isPrerelease"] or "-" in r.version
    if r.prerelease:
        report("WARN", "pre-release", "channels that skip pre-releases are expected to stay on the previous version")

    rc = r.conf.get("release", {})
    archive = r.fill(rc["archive"]) if rc.get("archive") else None
    checksum = r.fill(rc["checksum"]) if rc.get("checksum") else None
    others = [r.fill(a) for a in rc.get("assets", [])]
    if not (archive or checksum or others):
        report("WARN", "release files", "no [release] archive, checksum or assets in .release.toml, so the files are not checked")
    have = {}
    for n in [x for x in [archive, checksum, *others] if x]:
        have[n] = check(n in r.assets, f"asset {n}", bad="missing from the release")

    r.work = keep or tempfile.mkdtemp(prefix="release-verify-")
    os.makedirs(r.work, exist_ok=True)
    wanted = [n for n in (archive, checksum) if n and have.get(n)]
    if wanted:
        patterns = [x for n in wanted for x in ("--pattern", n)]
        ok, out = gh("release", "download", r.tag, "--repo", r.repo, "--dir", r.work, "--clobber", *patterns)
        if not ok:
            report("FAIL", "download the release files", out)
            return True
    if archive and have.get(archive):
        r.archive_sha = sha256(os.path.join(r.work, archive))
        if checksum and have.get(checksum):
            with open(os.path.join(r.work, checksum), encoding="utf-8", errors="replace") as f:
                words = f.read().split()
            published = words[0].lower() if words else ""
            check(published == r.archive_sha, "archive matches its checksum file", r.archive_sha[:16] + "…",
                  f"the file says {published or 'nothing'}, the archive is {r.archive_sha}")
        expected = [r.fill(x) for x in rc.get("archive_contains", [])]
        if expected:
            try:
                with tarfile.open(os.path.join(r.work, archive)) as t:
                    names = {n.lstrip("./") for n in t.getnames()}
                missing = [x for x in expected if x not in names]
                check(not missing, f"archive holds its {len(expected)} expected paths", bad="missing: " + ", ".join(missing))
            except tarfile.TarError as e:
                report("WARN", "archive contents", f"not a tar archive that Python can read ({e}); archive_contains was not checked")
    return True


def check_code_version(r):
    """The code at the tag carries the released version."""
    vfile = r.conf.get("version_file")
    if not vfile:
        return
    print("== version in the code")
    ok, text = gh("api", f"repos/{r.repo}/contents/{vfile}?ref={r.tag}", "-H", "Accept: application/vnd.github.raw")
    if not ok:
        report("FAIL", f"{vfile} at {r.tag}", text.splitlines()[0] if text else "not found")
        return
    found = version_in(text, r.conf.get("version_pattern", "{version}"))
    check(found == r.version, f"{vfile} at {r.tag} says {r.version}", bad=f"it says {found or 'no version (check version_pattern)'}: the tag was pushed without the version commit")


def check_homebrew(r, tap_override):
    """The formula in the tap points at this release, and its bottle is the one attached to it."""
    hc = r.conf.get("homebrew")
    if not hc:
        return
    tap = tap_override or hc.get("tap")
    if not tap:
        report("WARN", "homebrew", "[homebrew] has no tap")
        return
    formula_name = hc.get("formula", r.name)
    path = f"Formula/{formula_name}.rb"
    rc = r.conf.get("release", {})
    archive = r.fill(rc["archive"]) if rc.get("archive") else None
    want_bottles = hc.get("bottles", True)
    bottle_re = re.compile(rf"{re.escape(formula_name)}-{re.escape(r.version)}\.([a-z0-9_]+)\.bottle(?:\.\d+)?\.tar\.gz")
    bottles = sorted(n for n in r.assets if bottle_re.fullmatch(n))

    print("== homebrew")
    ok, formula = gh("api", f"repos/{tap}/contents/{path}", "-H", "Accept: application/vnd.github.raw")
    if not ok:
        report("FAIL", f"{path} exists in the tap", f"{tap}: {formula.splitlines()[0] if formula else 'not found'}")
        return
    report("PASS", f"{path} exists in the tap", tap)

    url = re.search(r'^  url "(.*)"$', formula, re.M)
    fsha = re.search(r'^  sha256 "([0-9a-f]{64})"$', formula, re.M)
    fver = re.search(r'^  version "(.*)"$', formula, re.M)
    url, fsha = (url.group(1) if url else None), (fsha.group(1) if fsha else None)
    on_this = bool(url) and (f"/{r.tag}/" in url or (archive is not None and url.endswith("/" + archive)))
    if fver:
        on_this = on_this and fver.group(1) == r.version
    if r.prerelease and not hc.get("prereleases", False):
        check(not on_this, "formula is not on the pre-release", "it stays on the previous release", f"the formula points at pre-release {r.version}")
        return
    if not on_this:
        # A tap carries one version: once a newer release is out, an older one is rightly gone from it.
        ok, latest = gh("release", "view", "--repo", r.repo, "--json", "tagName", "--jq", ".tagName")
        if ok and latest.strip() != r.tag:
            report("SKIP", "homebrew", f"the tap follows the latest release ({latest.strip()}), not {r.tag}")
            return
    if not check(on_this, "formula is on this release", r.version, f"its url is {url}: the tap was not updated for {r.tag}"):
        check_homebrew_job(r, hc)
        return
    if archive:
        check(url == f"{r.base}/{archive}", "formula url is the release archive", bad=f"{url}, expected {r.base}/{archive}")
    if r.archive_sha:
        check(fsha == r.archive_sha, "formula sha256 is the archive's", bad=f"formula {fsha}, archive {r.archive_sha}: brew install would refuse the download")

    if want_bottles:
        check(bool(bottles), "bottle attached to the release", ", ".join(bottles), f"no {formula_name}-{r.version}.<tag>.bottle.tar.gz in the release: the bottle step did not run or failed")
        block = re.search(r"^  bottle do\n(.*?)^  end$", formula, re.M | re.S)
        if check(bool(block), "formula has a bottle block", bad="without one Homebrew builds from source and demands current Command Line Tools"):
            body = block.group(1)
            root = re.search(r'root_url "(.*)"', body)
            check(bool(root) and root.group(1) == r.base, "bottle root_url is this release", bad=f"{root.group(1) if root else 'none'}, expected {r.base}")
            tags = re.findall(r'([a-z0-9_]+): +"([0-9a-f]{64})"', body)
            check(bool(tags), "bottle block lists a bottle", bad="no '<tag>: \"<sha256>\"' line")
            if hc.get("any_skip_relocation"):
                check("cellar: :any_skip_relocation" in body, "bottle is relocatable (any_skip_relocation)", bad="the binaries should need no relocation")
            listed = set()
            for btag, bsha in tags:
                name = next((b for b in bottles if bottle_re.fullmatch(b).group(1) == btag), f"{formula_name}-{r.version}.{btag}.bottle.tar.gz")
                listed.add(name)
                if not check(name in r.assets, f"bottle {btag} is attached to the release", name, f"the formula lists {name} but the release does not have it: brew install fails with 404"):
                    continue
                ok, out = gh("release", "download", r.tag, "--repo", r.repo, "--dir", r.work, "--clobber", "--pattern", name)
                if not ok:
                    report("FAIL", f"bottle {btag} downloads", out)
                    continue
                local = os.path.join(r.work, name)
                actual = sha256(local)
                check(actual == bsha, f"bottle {btag} sha256 matches the formula", bad=f"formula {bsha}, file {actual}")
                # What brew does: GET <root_url>/<name>.
                ok, code = run("curl", "-fsSIL", "-o", "/dev/null", "-w", "%{http_code}", f"{r.base}/{name}")
                check(ok and code.strip() == "200", f"bottle {btag} downloads from its URL", bad=f"HTTP {code.strip()}")
                check_bottle(r, hc, formula_name, local)
            extra = [b for b in bottles if b not in listed]
            if extra:
                report("WARN", "bottles in the release that the formula does not list", ", ".join(extra))
            wanted_tag = hc.get("bottle_tag")
            if wanted_tag and tags and wanted_tag not in {t for t, _ in tags}:
                report("WARN", "bottle label", f"{', '.join(t for t, _ in tags)}; without {wanted_tag} users on older systems get no bottle")

    print("== formula source")
    source = hc.get("source")
    if source:
        ok, src = gh("api", f"repos/{r.repo}/contents/{source}?ref={r.tag}", "-H", "Accept: application/vnd.github.raw")
        if not ok:
            report("WARN", "formula source at the tag", f"no {source} at {r.tag}")
        else:
            same = strip_release_specifics(src) == strip_release_specifics(formula)
            report("PASS" if same else "WARN", f"tap formula matches {source} at the tag",
                   "" if same else "they differ beyond url, sha256 and bottle: the tap was edited by hand, or written from another commit")
    ok, out = gh("api", f"repos/{tap}/commits?path={path}&per_page=1", "--jq", ".[0] | [(.commit.message | split(\"\\n\")[0]), .commit.author.date] | @tsv")
    if ok and out.strip():
        message, date = (out.strip().split("\t") + [""])[:2]
        report("PASS" if r.version in message else "WARN", "last tap commit for the formula", f"'{message}' on {date[:10]}")
    check_homebrew_job(r, hc)


def strip_release_specifics(formula):
    """A formula without what differs per release: url, sha256, version and the bottle block."""
    text = re.sub(r"^  bottle do\n.*?^  end\n\n?", "", formula, flags=re.M | re.S)
    for field in ("url", "sha256", "version"):
        text = re.sub(rf'^  {field} ".*"$', f"  {field}", text, flags=re.M)
    return text.strip()


def check_bottle(r, hc, formula_name, path):
    """The bottle unpacks to <formula>/<version>/bin/* and its binaries are whole."""
    binaries = hc.get("binaries", [])
    prefix = f"{formula_name}/{r.version}"
    with tarfile.open(path) as t:
        names = set(t.getnames())
        check(f"{prefix}/INSTALL_RECEIPT.json" in names, "bottle has its install receipt", bad=f"no {prefix}/INSTALL_RECEIPT.json")
        if not binaries:
            return
        missing = [x for x in binaries if f"{prefix}/bin/{x}" not in names]
        if not check(not missing, f"bottle holds its {len(binaries)} binaries", bad="missing: " + ", ".join(missing)):
            return
        out = tempfile.mkdtemp(prefix="release-bottle-")
        for x in binaries:
            if hasattr(tarfile, "data_filter"):
                t.extract(f"{prefix}/bin/{x}", out, filter="data")
            else:
                t.extract(f"{prefix}/bin/{x}", out)
    bindir = os.path.join(out, formula_name, r.version, "bin")
    if hc.get("codesign"):
        if platform.system() != "Darwin":
            report("SKIP", "bottle binaries are validly signed", "not on macOS")
        else:
            bad = [x for x in binaries if not run("codesign", "--verify", "--strict", os.path.join(bindir, x))[0]]
            check(not bad, "bottle binaries are validly signed", bad="codesign rejects: " + ", ".join(bad))
    vbin = hc.get("version_binary")
    if vbin:
        ok, said = run(os.path.join(bindir, vbin), "--version")
        if not ok and ("Exec format" in said or "Bad CPU" in said or platform.system() != "Darwin"):
            report("SKIP", f"bottle {vbin} reports the version", "the binary does not run on this machine")
        else:
            check(ok and r.version in said, f"bottle {vbin} reports the version", r.version, f"it says '{said.strip()}'")


def find_run(r):
    """The Release workflow run that made the tag."""
    if hasattr(r, "_run"):
        return r._run
    workflow = r.conf.get("release_workflow", "release.yml")
    ok, out = gh("run", "list", "--repo", r.repo, "--workflow", workflow, "--limit", "30",
                 "--json", "databaseId,headBranch,headSha,event,conclusion,status,createdAt")
    runs = json.loads(out) if ok else []
    # A pushed tag runs on the tag; a manual run starts on the branch and makes the tag, so its commit
    # is the tag's or the one before the version commit.
    found = next((x for x in runs if x["headBranch"] == r.tag), None)
    if found is None:
        ok, shas = gh("api", f"repos/{r.repo}/commits/{r.tag}", "--jq", "[.sha, (.parents[0].sha // \"\")] | @tsv")
        candidates = set(shas.split()) if ok else set()
        found = next((x for x in runs if x["headSha"] in candidates), None)
    jobs = []
    if found:
        ok, out = gh("run", "view", str(found["databaseId"]), "--repo", r.repo, "--json", "jobs")
        jobs = json.loads(out)["jobs"] if ok else []
    r._run = (found, jobs)
    return r._run


def check_workflow(r):
    print("== release workflow")
    found, jobs = find_run(r)
    if found is None:
        report("WARN", "Release workflow run for the tag", "none found among the last 30 runs")
        return
    rid = found["databaseId"]
    check(found["conclusion"] == "success", "Release workflow run", f"run {rid} succeeded",
          f"run {rid} is {found['conclusion'] or found['status']}: gh run view {rid} --repo {r.repo} --log-failed")
    bad = [f"{j['name']} ({j['conclusion'] or j['status']})" for j in jobs if j["conclusion"] not in ("success", "skipped")]
    if bad:
        report("FAIL", "workflow jobs", ", ".join(bad))
    skipped = {s["name"] for j in jobs for s in j.get("steps", []) if s.get("conclusion") == "skipped"}
    skipped |= {j["name"] for j in jobs if j["conclusion"] == "skipped"}
    for step in r.conf.get("release", {}).get("required_steps", []):
        check(step not in skipped, f"step '{step}' ran", bad="it was skipped, so the run is green without having done it")


def check_homebrew_job(r, hc):
    """A green run can have skipped publishing: look at the job and its publish step."""
    found, jobs = find_run(r)
    if found is None:
        return
    rid = found["databaseId"]
    wanted = hc.get("job", "Homebrew").lower()
    job = next((j for j in jobs if wanted in j["name"].lower()), None)
    if job is None:
        report("FAIL", "homebrew job", f"run {rid} has no job named like '{hc.get('job', 'Homebrew')}': the tag was built by a workflow without it")
        return
    publish = hc.get("publish_step", "Push the formula")
    skipped = [s["name"] for s in job.get("steps", []) if s.get("conclusion") == "skipped"]
    if job["conclusion"] != "success":
        report("FAIL", "homebrew job", f"{job['conclusion'] or job['status']}: gh run view {rid} --repo {r.repo} --log-failed")
    elif any(publish in s for s in skipped):
        report("FAIL", "homebrew job", f"it skipped '{publish}': the tap token is not set, or the job decided not to publish")
    else:
        report("PASS", "homebrew job", "published to the tap")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("version", nargs="?", help="version to check, e.g. 0.2.3 (default: the latest release)")
    ap.add_argument("--config", help="the settings file (default: .release.toml at the repository root)")
    ap.add_argument("--repo", help="owner/name on GitHub (default: repo in the settings, else this directory's)")
    ap.add_argument("--tap", help="check this tap instead of the one in the settings (a fork)")
    ap.add_argument("--keep", metavar="DIR", help="keep the downloaded files in DIR")
    ap.add_argument("--help-config", action="store_true", help="describe .release.toml and exit")
    a = ap.parse_args()
    if a.help_config:
        print(CONFIG_HELP)
        return 0

    ok, out = gh("auth", "status")
    if not ok:
        sys.exit("the GitHub CLI is missing or not signed in: brew install gh && gh auth login")

    config = a.config
    if not config:
        ok, root = run("git", "rev-parse", "--show-toplevel")
        config = os.path.join(root.strip() if ok else os.getcwd(), ".release.toml")
    conf = load_config(config)
    if not conf:
        print(f"note: no settings in {config}; checking only what every GitHub release has (see --help-config)")
    repo = a.repo or conf.get("repo")
    if not repo:
        ok, out = gh("repo", "view", "--json", "nameWithOwner", "--jq", ".nameWithOwner")
        if not ok:
            sys.exit("cannot tell which repository to check: pass --repo owner/name")
        repo = out.strip()
    r = Release(conf, repo, conf.get("name") or repo.split("/")[-1])

    if check_release(r, a.version, a.keep):
        check_code_version(r)
        check_homebrew(r, a.tap)
        check_workflow(r)
    fails, warns = results.count("FAIL"), results.count("WARN")
    print(f"\n{results.count('PASS')} passed, {fails} failed, {warns} warnings")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
