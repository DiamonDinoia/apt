# Maintaining this repository

## Build and publish pipeline

`nightly.yml` runs on cron `17 4 * * *`, on dispatch, and on pushes to main:

1. `python3 mirror.py sync --max 4` rotates new trunk nightlies into the
   `mirror` release.
2. The runner commits the rewritten `mirror-manifest.json` back to main.
3. `python3 build.py` builds `out/`: the debs, `Packages`, `Release`, and with
   `GPG_KEY_ID` set also `InRelease`, `Release.gpg` and `KEY.gpg`.
4. `./test_repo.sh`, then `./test_install.sh`, then `./test_gcc17.sh --local`
   for the gcc nightly, then `./test_compilers.sh --new` for each compiler whose
   version is not published yet.
5. The publish step uploads the changed debs to the `repo` release, then the
   index, and then deletes the assets that are no longer in the index.
6. `./test_gcc17.sh` runs the published-path battery.

The validate workflows run the container suites out of band:
`validate-compilers.yml` (`test_compilers.sh`, sharded matrix),
`validate-failure-modes.yml` (`test_failure_modes.sh`). `validate-index.yml`
checks the published index each day (`check_index.sh`, `test_handover.sh`).
`bulk-sync.yml` refreshes the catalog, mirrors new payloads in chunks and commits
both files.

## Machine files

One writer per file; edit the writer, never the file:

    catalog.json          catalog.py
    mirror-manifest.json  mirror.py
    exceptions.json       test_compilers.sh ("cutoff"),
                          test_failure_modes.sh ("relr")

`build.py` merges those with `packages.toml`; `build.py --dump-spec` prints the
merged spec, the single interface every test reads.

## Add a package

Append a block to `packages.toml`. `install` picks the shape:

    deb          download a .deb and unpack it into /
    member       download one executable into /usr/bin; `member` names it when
                 the payload is an archive
    tree         unpack into /opt/<name>, symlink the launcher into /usr/bin,
                 write a desktop entry
    passthrough  serve a fork-built .deb bit-identical, keeping its maintainer
                 scripts

The version resolves from a GitHub release (`repo`), a JSON feed
(`json` + `json_path` + `version_re`), a text page (`text` + `text_re`), or a
redirect target (`url` + `version_re`). A release entry needs no `asset`: a
passthrough takes `<name>_<version>_(amd64|all).deb` and the newest version,
anything else the one x86-64 Linux file of its install type, never a musl or
debug build. Set `asset` (and `version_re`) only when that default does not
match exactly one file; the build fails then. A `repo` must be public: the nightly
reads it with the workflow's `GITHUB_TOKEN`, and that token gets a 404 from a
private repository. When an upstream read fails, the nightly keeps the last
published .deb and fails at the end. `defer_to_debian = true` moves the name
from the 600 pin to 100. `icon`, `desktop_name` and `desktop_categories` cover
GUI applications. Compiler payloads are never entries: one bundle per
`catalog.json` entry, derived by `build.py`.

## Signing key

The workflow expects a `GPG_PRIVATE_KEY` secret holding an ASCII-armoured
private key used for nothing else:

    gpg --batch --quick-generate-key 'DiamonDinoia apt <mbarbone@flatironinstitute.org>' rsa4096 sign never
    gpg --armor --export-secret-keys <key-id> | gh secret set GPG_PRIVATE_KEY --repo DiamonDinoia/apt

`GPG_KEY_ID` is the id of the imported key. Without it `build.py` leaves the
index unsigned and skips the bootstrap package. The public half is published
as `KEY.gpg`, so it is never committed.

## The pin

The bootstrap package installs `/etc/apt/preferences.d/diamondinoia`:

    Package: *
    Pin: release l=diamondinoia
    Pin-Priority: -1

    Package: act android-studio clion diamondinoia-apt diamondinoia-repo-cuda
     diamondinoia-repo-juno difftastic discord galaxybudsclient ghostty
     intel-sde lazygit lua-language-server stylua watchexec zed zoom
    Pin: release l=diamondinoia
    Pin-Priority: 600

    Package: clevo-keyboard-dkms clevofan-dkms ec-sys-dkms juno-drivers-diamon
     juno-kde-fancontrol
    Pin: release l=diamondinoia
    Pin-Priority: 500

    Package: gcc-* clang-*
    Pin: release l=diamondinoia
    Pin-Priority: 100

The -1 catch-all vetoes anything no stanza claims. 600 covers the wrappers and
repo packages, 500 the fork-built passthrough packages, and 100 the compiler
namespace, which defers to the distribution. The bootstrap's version tracks
the files it ships, so a changed pin or key offers an upgrade.

## Third-party sources

The bootstrap package also installs these third-party apt sources with the keys
that verify them:

    brave  claude-desktop  cursor  github-cli  google-cloud-cli  llvm
    nvidia-container-toolkit  onlyoffice  tailscale  vscode  yazi

Every key is fetched at build time and checked against a SHA-256 in
`packages.toml`; a rotated key fails the build, not the install. Two are
hardware-specific and ship as their own packages:
`diamondinoia-repo-cuda` (NVIDIA's debian13 repository; the old debian12 key
self-certifies with SHA-1 and sqv rejects it) and `diamondinoia-repo-juno`.
Machines carrying hand-added copies can drop them:

    sudo rm /etc/apt/sources.list.d/cuda-debian12-x86_64.sources
    sudo rm /etc/apt/sources.list.d/juno-debian.sources /etc/apt/keyrings/juno.gpg

## The Compiler Explorer mirror

`mirror.py` moves `catalog.json` payloads onto the `mirror` release and records
sha256, size and a per-payload analysis into `mirror-manifest.json` at mirror
time. Stables are immutable: a size or ETag change upstream is an alarm and
`mirror.py check` exits 1 naming it. A stable that a newer point release replaced
is deleted 14 days after the published index stops naming it, because a GitHub
release holds at most 1000 assets. Trunk nightlies rotate: a dated payload is
deleted only when the published index was fetched and verified, no package
names the payload, it is at least 14 days old, and it is not the newest dated
asset of its class in its family (renamed payloads and raw dated leftovers
each protect their own newest). A family whose keys cannot be listed is
skipped for pruning; assets that never finished uploading are corrupt
leftovers and are still removed.

`bulk-sync` runs `python3 catalog.py generate` each day, mirrors up to 40 payloads
and commits `catalog.json` with the manifest. A refresh that fails its selftest is
dropped with a warning, and the committed catalog stays. Each series keeps its
published .deb until its new payload is mirrored. Names that Debian removes stay
in the recorded inventory. When the refresh changes the relations of a published
bundle, `catalog.json` gives that bundle a `+bN` version under `binnmu`. The daily
`validate-index` run fails when the catalog is over 30 days old and a packaged
series has a newer release: the `bulk-sync` log then has the reason.

Bundle names use Debian's spelling where Debian has one. Versions are
`<series>~ce<upstream>-R` for stables and `<major>~trunk<date>` for nightlies,
both below every version shape the archive spells, which is proven with
`dpkg --compare-versions` against the recorded corpus. Majors are probed from
the payload, so the day trunk becomes 18 that upload probes 18 and is named
for it. The old major keeps its newest nightly until a stable release of that
major is mirrored. Bundle `Depends` come from the recorded NEEDED-soname union, plus
`libc6-dev` always. `libxml2` is a `Recommends`, when the payload ships gcobol
or a tool NEEDs it: only optional tools use it, and sid has no `libxml2`.
There the shared `libgcobol` does not link (use `-static-libgcobol
-Wl,--as-needed`) and the `c-index-test` of clang 3.x does not start.

### The gcc-17 partition

`gcc-17` installs to `/opt/gcc-17` and puts its commands on `PATH` under
Debian's own `-17` names:

    gcc-17     g++-17        cpp-17         gfortran-17
    gccgo-17   gdc-17        gm2-17         gcobol-17
    gccrs-17   ga68-17
    gcc-ar-17  gcc-nm-17     gcc-ranlib-17
    gcov-17    gcov-dump-17  gcov-tool-17   lto-dump-17
    gnat-17    gnatbind-17   gnatchop-17    gnatclean-17  gnatkr-17
    gnatlink-17  gnatls-17   gnatmake-17    gnatname-17   gnatprep-17

Every payload bin/ name is one of the names above (a link or the `gcc-17`
launcher) or an excluded name in exactly one class. Counts move when a trunk
snapshot adds or drops a tool, so this text states rules, not counts. The
bundled binutils and gprofng are excluded because the driver finds them
itself. The `x86_64-linux-gnu-` aliases are excluded because they alias
drivers already linked, spelled without a version, so linking them would have
to invent a name no current Debian `gcc-NN` ships. `c++` is excluded because
Debian gives it no `-NN` spelling. `gcobc` is excluded because it is a shell
script that finds `gcobol` through `$0`, so a `/usr/bin/gcobc-17` symlink
retargets that lookup at a binary that exists nowhere. `go` and `gofmt` are
excluded because they are built against the payload's own `libgo` with no
loader path. `build.py --selftest` re-derives this partition from the frozen
fixture `tests/gcc17-partition.json` and refuses any other accounting. A tool
that no rule knows gets the class `unclassified`: the build prints `WARN`, the
bundle ships, and the tool gets no link until a rule names it.

## Known limits

A glob spanning several series of one unversioned-analog family (`gcc-*-avr`,
`gcc-*-arm-none-eabi`) cannot resolve, because the series conflict on their
shared unversioned name; install one series by name.

## Failure classes

The failure classes are loud by design, and a suite proves the exact text
rather than the intent. A major or asset that disappears from under a pinned
spec stops the build with `no asset matches ...; have: ...`, which
`test_failure_modes.sh` drives through a mutated listing. A package without
a fixed `tag` follows upstream's latest release, and upstream can publish it
before its assets upload. If that release has no assets, the newest older
release with a match stands in, the build prints `WARN`, and the run stays
green. An empty release cannot be a rename, so this fallback has no time
limit. A release whose assets all miss the pattern gets the same fallback
for `GRACE_DAYS` (1) day in `build.py`, then stops the build as a rename.
The fallback reads the 100 newest releases only. A payload whose
bytes disagree with the pinned hash dies at the package's hash gate
(`did not match`), and a tarball truncated past the hash dies in extraction
with no partial tree left behind; both arms are `test_failure_modes.sh`.
A series-wide glob over an unversioned-analog cross family aborts apt with
`Reached two conflicting assignments`, asserted verbatim by
`test_compilers.sh`.

A package that fails its rebuild keeps its last published .deb in the index,
and the run still goes red. The nightly names each such package in
`failed-packages.txt`. The bootstrap and the `diamondinoia-repo-*` packages do the
same when a vendor key changes or its server is down. A failed package that was
never published is left out, and the others go live.

Each test before the publish runs through `gate.sh`. A test that exits 75 names the
bad packages in `install-failed.txt`. `gate.sh` calls `build.py --hold`, which puts
their published .debs back, and the other packages go live. Each other failure is a
fault of the repository itself and stops the publish. These faults hold a package:

- its payload does not answer (`test_repo.sh`);
- it fails `test_install.sh`, or `test_gcc17.sh --local` for the gcc nightly, or
  `test_compilers.sh --new` for a new compiler version;
- apt cannot read a third-party source for about 4 minutes. This holds the package that
  ships the source: the bootstrap or a `diamondinoia-repo-*` package.
  `apt_install.sh --update` disables the source in the test containers, so that the
  other packages are tested without it.

A failed `mirror.py sync` does not stop the publish, but the run goes red at the end.
A held nightly compiler is only a warning while its published version is at most
7 days old, because a later nightly usually repairs it. Then the run goes red.

Each scheduled workflow ends with `notify.yml`. A failed scheduled run is started
once more. If that run fails too, `notify.py` opens one issue per workflow with the
failed step and its `FAIL` lines. The same cause adds nothing to an open issue, a
new cause adds a comment, and a green run closes the issue.

A wrapper whose content changes at a published version needs a `BINNMU` entry in
`build.py`. The build prints `WARN` for an entry whose base version is gone. Drop
that entry.

## Test suites

- `test_repo.sh` runs before anything is published: a throwaway apt
  configuration against the built repository, index/payload/hash probes, the
  pin-policy coverage probe, the offline bundle-rule selftest, and the
  documentation checks that diff this file and `README.md` against the machine
  files. Positive controls back every class.
- `test_install.sh` installs every wrapper and passthrough package alone in a
  clean `debian:sid` container; package names as arguments test a subset.
  A `member` program must also answer `--version`, and the programs of a `tree`
  must find each library: both fail when `depends` misses one.
  A program with a desktop entry must also open a window, because `ldd` does not
  show a library that the program opens at run time.
  `apt_install.sh` does each install. When a sid transition leaves a Debian
  dependency that Debian alone cannot install, the package is only a warning,
  but only if its deb is byte-identical to the published one. Otherwise the
  run fails.
- `test_compilers.sh` is the compiler matrix over the catalog, sharded
  deterministically, in `debian:sid` and `debian:trixie` containers: install by
  name=version, linker and `ldd` sweeps, `exceptions.json` asserted in both
  directions, compile smoke tests. With `--new` it tests `out/` before the publish,
  but only the compilers whose version is not published yet. After exit 75
  `install-failed.txt` names the bad ones, or each new one when the suite itself failed.
- `check_index.sh` asks apt, in clean containers, to simulate the install of each
  published package (`debian:sid`) and of each compiler (`debian:trixie`). It
  fails when this repository shadows a Debian compiler. `tests/check_index.sh`
  plants faults that must make it fail, and `selftest.yml` runs it on every push.
- `test_handover.sh` installs one published cross compiler in `debian:sid`, then
  lets `apt upgrade` replace it with Debian's package of the same name.
- `test_failure_modes.sh` carries the failure-mode arms the other suites do
  not duplicate: the mutated listing, truncated tarballs, the mirror
  ghost-asset control, the version-order gate, and the RELR measurements
  recorded into `exceptions.json`. `--offline` runs the controls that need no
  container, and `selftest.yml` does that on every push.
- `test_gcc17.sh` runs after publishing: released bootstrap install, upgrade
  of a stale pinned install, the newest gcc nightly from the published index,
  and the payload's compile battery. With `--local` it tests `out/` before the
  publish, and exit 75 means that only the nightly itself is bad.
