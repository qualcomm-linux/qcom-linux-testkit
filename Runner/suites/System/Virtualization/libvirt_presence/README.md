# libvirt_presence

Checks whether the `virsh` libvirt client is executable and can report its version. The test runs locally on the DUT.

## Result semantics

- **PASS** when `virsh --version` completes successfully within five seconds.
- **SKIP** when `virsh` is not available and libvirt is optional
  (`REQUIRE_LIBVIRT=false`).
- **FAIL** when `virsh` is not available but required (`REQUIRE_LIBVIRT=true`),
  or when the version query fails or times out.

The `--require-libvirt true|false` command-line option defaults to `false`.
The LAVA parameter `REQUIRE_LIBVIRT` is passed to this option. Set it to `true`
on DUTs where the client must be installed. Supported Debian, Ubuntu, and
CentOS systems attempt configured package recovery before applying this
optional or required result.

## Output

The test writes `libvirt_presence.res` in its invocation directory. Version
output is stored under a unique directory in `results/libvirt_presence/` and
is replayed even when the command fails or times out.
