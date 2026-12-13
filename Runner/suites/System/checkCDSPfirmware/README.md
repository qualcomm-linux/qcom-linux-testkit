\# checkCDSPfirmware



Verifies that CDSP firmware is configured and that all matching CDSP remoteproc

instances are running on the DUT. The test runs locally on the DUT and does not

use `adb`.



\## What this test checks



The test searches the remoteproc sysfs entries under:



\- `/sys/class/remoteproc/`

\- `/sys/remoteproc/` if the class path is unavailable



It identifies CDSP entries using the remoteproc `name` or configured `firmware`

path, then reads the state of each matching entry.



\## Expected result



For every identified CDSP remoteproc entry:



\- The firmware attribute is readable.

\- The state is `running`.



The test fails if no CDSP entry is found, a matching entry's state cannot be

read, or any matching entry is not running.



\## Requirements



\- The DUT must expose remoteproc information through sysfs.

\- The test must have permission to read the relevant remoteproc `name`,

&#x20; `firmware`, and `state` attributes.

\- The testkit `Runner` directory, including `init\_env` and shared utilities,

&#x20; must remain together.



\## Run



From this suite directory:



```sh

./run.sh

