# Linux package repositories

Solco installs and updates through each Linux distribution's own package
manager. The install commands are in the [README](../README.md#linux).

| Route | What it serves | Where it lives |
| --- | --- | --- |
| apt (Debian 13+, Ubuntu 24.04+) | the .deb native-packages builds | [pkgs.plenty.is/apt](https://pkgs.plenty.is/apt), `plenty` and `plenty-beta` |
| dnf (Fedora 40+) | the .rpm native-packages builds | [pkgs.plenty.is/rpm](https://pkgs.plenty.is/rpm), `plenty` and `plenty-beta` |
| pacman (Arch) | the Arch package native-packages builds | [pkgs.plenty.is/arch](https://pkgs.plenty.is/arch), `plenty` and `plenty-beta` |
| AUR `solco-bin` (Arch) | the files of the release's `.deb` | [aur.archlinux.org/packages/solco-bin](https://aur.archlinux.org/packages/solco-bin) |
| Nix flake (NixOS, Nix) | the release's portable `.tar.gz` | `flake.nix`, `nix/` |
| apt and dnf here (retired) | nothing: empty, pointing at pkgs.plenty.is | `linux/apt/`, `linux/rpm/` |

## pkgs.plenty.is

Plenty's signed apt, dnf and pacman repositories, which ZapFast, TonePush and
Takt publish to as well. They live in a Cloudflare R2 bucket (`pkgs`, under
`apt`, `rpm` and `arch`), are signed with Plenty's repository key
(`B0B9 5BF2 B3E8 8339 9AD4  0821 0F7B 5D50 F63E 25E8`) and keep each
package's newest five versions. The configuration is in the private source's
`native-packages.yaml` (its `PACKAGING.md`, "Hosted repositories").

Each has a beta channel, a repository of its own in `beta/`, named
`plenty-beta`:

- a prerelease (`-alpha.N`, `-beta.N`) goes to `plenty-beta` alone;
- a stable release goes to `plenty` and then to `plenty-beta`, so the beta
  channel always has the newest release and stable the newest stable one.

Versions are ordered alpha < beta < final: apt and dnf as `1.0.0~beta.1`,
pacman as `1.0.0beta.1`. pacman takes a package from the first repository in
`pacman.conf` that has it, so `[plenty-beta]` goes above `[plenty]`.

The Arch package is built for the pacman repository only; it is not a release
download, and `collect_stable_packages.rb` leaves it out of the release. The
RPMs there are the build's own, without Solco's package signature (the
`.repo` sets `repo_gpgcheck=1`, `gpgcheck=0`, as for every app there); the
release downloads keep it.

Fedora's Copr and Ubuntu's PPAs only take free software, so Plenty hosts its
own repositories. Debian 12 and Ubuntu 22.04 cannot install the package: it
needs glibc 2.39.

### Publishing

`release.yml`'s **Publish to pkgs.plenty.is** job (`hosted-repositories`)
runs after the release job, while the repository variable `PUBLISH_HOSTED` is
`true`. The release job keeps the build native-packages made as the
`hosted-repository-packages` artifact (a prerelease's complete build, a stable
release's Linux build), before it signs the RPMs it uploads. The job checks
out the release's private source, installs the native-packages version its
`native-packages.yaml` names, and runs
`native-packages publish --to apt,dnf,pacman`, which takes the bucket's lock,
adds Solco's packages to the shared indexes and uploads them.

It runs in the `linux-repositories` environment, which only `main` may use
and which holds:

- `NATIVE_PACKAGES_GPG_KEY`: Plenty's repository signing key, armoured;
- `NATIVE_PACKAGES_GPG_PASSPHRASE`: its passphrase (empty for none);
- `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY`: the R2 credentials
  ("Cloudflare R2 pkgs publisher" in 1Password's Plenty vault).

A missing secret fails the job. The repositories keep their own copies of the
packages, so the job doesn't race the retirement of older release downloads.
A failed run can be rerun on its own while the artifact lasts (three days).

Every app publishing RPMs to pkgs.plenty.is must be on native-packages 0.16
or later before a beta publishes: earlier versions index every RPM in the
repository, betas included, into stable.

## Solco's own apt and dnf repositories (retired)

Until pkgs.plenty.is, this repository served signed apt and dnf repositories
in `linux/`, holding only metadata that pointed at the release downloads.
`linux_repositories.rb retire`, run once by the **Linux repositories**
workflow with **retire**, writes their last state:

- every apt suite and dnf channel lists no packages, so nothing names a
  retired download, and stays signed with Solco's key;
- apt's `Release` changes its `Label` to "Solco moved to pkgs.plenty.is". The
  next update shows it, `E: Repository '...' changed its 'Label' value from
  'Solco' to 'Solco moved to pkgs.plenty.is'`, and skips the repository until
  the user removes the source or accepts the change (`apt` asks,
  `apt-get update --allow-releaseinfo-change`). dnf has no such message and
  just finds no updates;
- `solco-beta.sources` and `solco-beta.repo` start with a notice to delete
  them and add pkgs.plenty.is instead;
- `linux/state.json` records `retired`, and later updates leave `linux/apt`
  and `linux/rpm` alone.

Installed copies stay installed and update once their users add
`plenty-beta`. The README says how.

`linux/solco-packages.asc` (RSA 4096, no expiry, fingerprint
`61A8 5B1F 7706 63CC D1A9  D262 5DF3 0EBB 7D46 44E7`) still signs the retired
repositories and the RPMs the release uploads. The private key and its
revocation certificate are in 1Password ("Solco Linux package repository
signing key (2026-10-28)"). Workflows read it from the
`LINUX_REPOSITORY_SIGNING_KEY` secret, together with `AUR_SSH_KEY` and
`AUR_KNOWN_HOSTS`. All three are in the `release-signing` environment (the
release job, behind its approval) and in the `linux-repositories` environment
(the catch-up workflow).

## Automation

The release job updates the AUR and the Nix sources right after it publishes
a release and before it removes older releases, so neither names a deleted
download. The steps live in `.github/actions/linux-repositories`; the release
job runs them from the published workflow revision, and a failure stops the
retirement of older releases.

`.github/workflows/linux-repositories.yml` runs the same steps when a release
build finishes, every six hours and by hand, to catch up after a failure. A
first job compares the releases with `linux/state.json` and the AUR's
version, without secrets. When something lags, the second job:

1. checks out the publisher key from the release's private source tag, as the
   release job does, and downloads the beta channel's `checksums.txt` and its
   signature, refusing any that do not match;
2. writes `nix/release.json` (`scripts/linux_repositories.rb update`), and
   with **retire** first the retired apt and dnf repositories
   (`scripts/linux_repositories.rb retire`);
3. commits them to `main` through the GitHub API, so GitHub signs the commit,
   and stops if `main` moved meanwhile (the next run starts again);
4. renders `packaging/aur/solco-bin/PKGBUILD.erb`, writes `.SRCINFO` with
   `makepkg` in an Arch container and pushes both to the AUR. `pkgrel` goes up
   when only the recipe changes.

The AUR package and the flake follow the newest release, alpha, beta or
stable, while Solco is in private beta. The AUR's version is `1.0.0beta.1`.

`scripts/test_linux_repositories.rb` covers the channel choice, signature and
checksum checks, the retired repositories, and the AUR versioning.

## Nix

`nix/package.nix` patches the portable archive with `autoPatchelfHook`. The
libraries Solco opens at run time (Vulkan, OpenGL, Wayland, X11, xkbcommon,
D-Bus) are in its run path. The flake allows only Solco as unfree, so
`nix run github:crmne/solco-releases` needs no `NIXPKGS_ALLOW_UNFREE`. The
overlay (`overlays.default`) leaves that to the user's configuration.

Graphics need the system's drivers: on NixOS this works as is. With Nix on
another distribution, the window may need a wrapper such as nixGL.

The polkit prompt for making a USB drive write quickly falls back to pkexec's
generic prompt, since the packaged policy names `/opt/solco/solco`.

### A nixpkgs package later

nixpkgs would need:

- downloads that stay available: nixpkgs pins a URL and hash, and release
  retention deletes a release's downloads when the next one is out. Keep the
  packaged version's downloads (for example, stop retiring stable releases),
  or mirror them somewhere permanent;
- a maintainer entry for Carmine in `maintainers/maintainer-list.nix`;
- `pkgs/by-name/so/solco/package.nix`, essentially `nix/package.nix` with
  `fetchurl` in place of `release.json`, `meta.license = lib.licenses.unfree`
  and `sourceProvenance = binaryNativeCode`, plus an update script;
- stable releases only: nixpkgs does not track private betas, and Hydra does
  not build unfree packages, so users build it from the download.
