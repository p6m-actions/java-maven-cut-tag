# Cut tag

This document specifies what `java-maven-cut-tag` does: how it reads the Maven project version,
how it bumps it, and what it commits, tags and pushes. The logic is `scripts/cut-tag.sh`, the
action's "Cut Tag" step.

Each normative statement carries a `<!-- claim: id -->` anchor, proven by the proofs in
`proofs/cut_tag.prova.lua`. Each proof builds a local bare "origin" and a clone of it (the
workflow's checkout), runs the script in the clone with a fake `mvn` first on `PATH`, and reads the
outcome from origin. The fake `mvn` prints the version from `pom.xml` the way
`exec:exec` with `${project.version}` does, and rewrites the `<version>` of every `pom.xml` the
way `versions:set` does, so nothing reaches GitHub or a Maven repository.

Three steps are delegated and not proven here: `p6m-actions/token-exchange` provides the push
credentials, `actions/setup-java` installs Temurin 21, and `actions/cache` caches `~/.m2`.

## The steps

<!-- claim: steps-wired -->
`action.yml` runs `p6m-actions/token-exchange`, then `actions/setup-java` with Java `21` from
`temurin`, then `actions/cache` on `~/.m2`, then the "Cut Tag" step (id `cut-tag`), which runs the
script with `version-level` in `INPUT_VERSION_LEVEL` and interpolates no input into its `run` line.
The action's `version` and `tag` outputs are that step's outputs.

## Before anything changes

<!-- claim: level-validated -->
`version-level` must be `patch`, `minor` or `major`. Any other value, including an empty one, fails
the step with `Error: version-level must be 'patch', 'minor', or 'major'` before anything is read,
committed or pushed.

<!-- claim: clean-checkout-required -->
The step fails without changing anything when the working directory isn't a git repository, or
when tracked files have uncommitted changes. Untracked files don't count as changes.

## The version

<!-- claim: version-from-maven -->
The current version is the last line not containing `INFO` that
`mvn -q -Dexec.executable=echo -Dexec.args='${project.version}' --non-recursive exec:exec` prints:
the root project's `<version>`.

<!-- claim: version-unreadable-fails -->
When that command prints no version, or fails, the step fails without changing anything.

<!-- claim: version-format -->
A `-SNAPSHOT` suffix is dropped before bumping. What remains must be `MAJOR.MINOR.PATCH`; any other
shape, such as `1.0` or `1.0.0-RC1`, fails the step with
`Error: Version format not recognized. Expected format: MAJOR.MINOR.PATCH`.

<!-- claim: bump-level -->
`major` bumps `X.Y.Z` to `X+1.0.0`, `minor` to `X.Y+1.0`, and `patch` to `X.Y.Z+1`. A snapshot
bumps from its base, so `1.4.2-SNAPSHOT` with `patch` releases `1.4.3`.

<!-- claim: existing-tag-refused -->
When the checkout already has the tag `vNEW`, the step fails with `Error: Tag vNEW already exists`
without changing anything. Only tags in the checkout count; the remote isn't asked.

## The release

<!-- claim: versions-set -->
The action writes the new version with
`mvn versions:set -DnewVersion=NEW -DgenerateBackupPoms=false`.

<!-- claim: bump-commit -->
It stages the root `pom.xml` and every other `pom.xml` outside `./target`, and commits them as
`Bump version to NEW`. Nothing else is staged.

<!-- claim: tag-pushed -->
It tags that commit with the annotated tag `vNEW`, message `Release vNEW`, then runs
`git push origin HEAD` and `git push origin vNEW`, and sets the `version` output to `NEW` and the
`tag` output to `vNEW`. A failed push fails the step and sets no outputs. The commit is pushed
first, so when only the tag push fails, the bump commit is already on the branch without its tag.
