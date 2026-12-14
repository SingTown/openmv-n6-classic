# CLAUDE.md

SingTown's fork of [openmv/openmv](https://github.com/openmv/openmv) for the OpenMV Cam N6 Classic,
board `OPENMV_N6_CLASSIC` (`boards/OPENMV_N6_CLASSIC/`). How to build the firmware in general is in
`docs/firmware.md`.

## Building and flashing

The OpenMV SDK and the board are on the Linux build host this checkout is on: build and flash here.

```bash
make -j16 -C lib/micropython/mpy-cross && make -j16 TARGET=OPENMV_N6_CLASSIC
```

- The build uses the SDK that `SDK_VERSION` names, in `~/openmv-sdk-<version>`; for a new version run
  `make sdk` once. A full build takes about a minute, a rebuild far less. A `build/` from before a
  submodule update can stop with "No rule to make target"; `make TARGET=OPENMV_N6_CLASSIC clean` first.
- A new git worktree needs its submodules first: `source tools/ci.sh && ci_update_submodules`. When
  it is done with, remove it with `git worktree remove --force`: git refuses to remove a worktree with
  initialized submodules otherwise.
- The board is on the build host's USB (`lsusb`: `37c5:1208`, or `37c5:9208` in the OpenMV bootloader).
  Other OpenMV boards are plugged in too, so find its REPL by the product ID rather than by number:
  ```bash
  for t in /dev/ttyACM*; do udevadm info -q property -n $t | grep -qx ID_MODEL_ID=1208 && echo $t; done
  ```
  To flash it, put it in the bootloader with `import machine; machine.bootloader()` on that REPL
  (115200 baud; the bootloader's own window after power-up is too short to catch), then
  ```bash
  dfu=~/openmv-sdk-$(cat SDK_VERSION)/bin/dfu-util bin=build/OPENMV_N6_CLASSIC/bin
  $dfu -w -d ,37c5:9208 -a 1 -D $bin/firmware.bin && $dfu -w -d ,37c5:9208 -a 3 -D $bin/romfs0.img --reset
  ```
  `dfu-util` is not on the PATH. Its final "error resetting after download" (exit status 74) is the
  board resetting itself, not a failed download.
