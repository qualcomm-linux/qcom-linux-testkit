# FastRPC_FARF_Runtime_Logging

Functional validation of FastRPC runtime FARF logging. Config 2/overlay build
required (FastRPC runtime, fastrpc_test and DSP skeletons).

The runtime library (`libadsprpc`/`libcdsprpc`, `log_config.c` in
quic/fastrpc) reads `<module>.farf` from the DSP library search path; its
content is `0x<mask> [files]` and enables DSP runtime log levels.

## What it does
For every runnable domain (ADSP, CDSP, GDSP0 ...) and PD (signed, and unsigned
where supported):
1. baseline `fastrpc_test` run without a `.farf` file;
2. run with `fastrpc_test.farf` (`0x1f`) in a temp dir prepended to
   `DSP_LIBRARY_PATH`, `ADSP_`, `CDSP_` and `SDSP_LIBRARY_PATH`;
3. remove the file and run again.

Client output, journal lines of the FastRPC daemons and the client (`_COMM`
adsprpcd, cdsprpcd, gdsprpcd, sdsprpcd, fastrpc_test) new in each run window
are scanned for DSP FARF lines. The kernel log is not a source. The default ERE
anchors on the DSP skeleton message origin
(`(calculator|hap_|dsp_skel)*.c:N` or `calculator_*:`), so generic host
library `file.c:N` lines do not count; host files such as apps_std,
fastrpc_apps_user, listener and rpcmem are excluded. The matched lines are
printed on PASS,
digits masked, minus the baseline lines and minus host-side `log_config`
lines. PASS: lines appear only with the file and all runs pass.
FAIL: a run fails, no new DSP line with the file, or lines persist after removal.

## Parameters
`--domain-name`, `--pd-mode both|signed-only|unsigned-only`, `--bin-dir`,
`--timeout`, `--settle`, `--farf-name`, `--farf-content`, `--farf-pattern`, `--deadline`,
`--result-name`; same names in capitals as environment variables / YAML params.

## SKIP reasons
Not root; `fastrpc_test` or the skeleton set missing; no runnable domain (a DSP
that fastrpc-healthcheck reports online is kept even when the healthcheck marks
it unsupported, for example without a firmware build ID);
runtime library without `log_config`/`.farf` strings; requested PD unsupported.

## Standalone usage
```
cd Runner/suites/Multimedia/FastRPC_FARF_Runtime_Logging
./run.sh --domain-name cdsp --pd-mode signed-only
cat FastRPC_FARF_Runtime_Logging.res
```
Evidence is kept under `results/FastRPC_FARF_Runtime_Logging`.

## Open gaps (follow-up suites)
- Concurrency: fastrpc_test clients on different domains/PDs sharing one
  `.farf` directory.
- Breadth: per-level masks (0x01..0x1f), malformed mask file (library prints
  `Invalid FARF logmask`), file-list mask and per-module file.
- The DSP text is relayed verbatim by the FastRPC library (adspmsgd), so the
  default pattern counts lines whose DSP text starts with the domain (ADSP, CDSP,
  CDSP1, GDSP0, GPDSP0 ...), after id fields on newer DSP images
  (`adsprpc:380081:285:  ADSP:[DS]: ...`) or directly on older ones such as the
  QCS6490 DSPs (`adsprpc:ADSP:fastrpc_uprocess.c:...`), plus lines with a DSP
  source file and no domain (the legacy `adsprpc: <file>.c:<line>:0x<id>:` format
  and the Shikra CDSP `adsprpc:<file>.c:<line>:<id>:<id>:` format), that are new compared with the
  baseline run; host library errors are not DSP output. On a FAIL the distinct
  journal lines of the baseline and the with-file run are printed. Change it with `--farf-pattern`. `--deadline` (default 600 s)
  stops new domain/PD runs and reports a FAIL when the budget is used up.
