\# checkGPDSPfirmware



Verifies that remoteproc entries using GPDSP firmware are running on the DUT.



\## Test procedure



1\. Inspect remoteproc firmware attributes.

2\. Identify remoteproc entries whose firmware name contains `gpdsp`.

3\. Read the state of every matching remoteproc entry.

4\. Verify that every matching entry reports `running`.



The test searches `/sys/class/remoteproc` and falls back to `/sys/remoteproc`

if the class path is unavailable.



\## Expected result



The test passes when at least one matching GPDSP firmware entry is found and

every matching entry has state `running`.



It fails if no matching GPDSP firmware is found, a matching entry's state

cannot be read, or any matching entry is not running.



\## Result



The test writes its result to:



```text

checkGPDSPfirmware.res

