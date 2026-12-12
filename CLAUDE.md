# CLAUDE.md

SingTown's fork of [openmv/openmv](https://github.com/openmv/openmv) for the OpenMV Cam N6 Classic,
board `OPENMV_N6_CLASSIC` (`boards/OPENMV_N6_CLASSIC/`). How to build the firmware in general is in
`docs/firmware.md`.

## Building on the Linux build host

The OpenMV SDK and the boards are on the Linux build host. From a Mac, edit here and build there
through `tools/remote.sh`: it mirrors this checkout, submodules included, to a directory of its own on
the build host (`tools/remote.sh dir` prints it; each git worktree gets its own) and runs the command
there. `tools/remote.sh` without arguments explains the rest.

```bash
tools/remote.sh run 'make -j16 -C lib/micropython/mpy-cross && make -j16 TARGET=OPENMV_N6_CLASSIC'
tools/remote.sh pull build/OPENMV_N6_CLASSIC/bin    # only when the files are needed here
```

- The build uses the SDK that `SDK_VERSION` names, in `~/openmv-sdk-<version>` on the build host; for a
  new version run `make sdk` there once. A first build takes about four minutes, a rebuild far less:
  `build/` stays on the build host between syncs.
- What the build writes stays in `build/` and `lib/micropython/mpy-cross/build/`, which are not synced.
  Never edit files in the build host's copy: the next sync puts back what is here.
- The board is on the build host's USB (`lsusb`: `37c5:1208`, or `37c5:9208` in the OpenMV bootloader).
  To flash it, put it in the bootloader with `import machine; machine.bootloader()` on its REPL
  (`/dev/ttyACM0`, 115200 baud; the bootloader's own window after power-up is too short to catch), then
  ```bash
  tools/remote.sh run 'dfu=~/openmv-sdk-$(cat SDK_VERSION)/bin/dfu-util bin=build/OPENMV_N6_CLASSIC/bin &&
      $dfu -w -d ,37c5:9208 -a 1 -D $bin/firmware.bin && $dfu -w -d ,37c5:9208 -a 3 -D $bin/romfs0.img --reset'
  ```
  `dfu-util` is not on the build host's PATH. Its final "error resetting after download" (exit status 74)
  is the board resetting itself, not a failed download.
- When a git worktree is done with, delete its directory on the build host (`tools/remote.sh rm`) and
  remove the worktree with `git worktree remove --force`: git refuses to remove a worktree with
  initialized submodules otherwise.
