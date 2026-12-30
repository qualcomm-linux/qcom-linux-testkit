#!/bin/sh
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

# Shared helpers for the AArch64 ID register suites. The suites read the ID
# registers through the operator-built static tool idregs-arm64, which prints
# one line per value:
#   idregs 1                      output format version, first line
#   el0 cpu<N> <REG> 0x<16 hex>   MRS from EL0 on CPU N (the kernel emulates
#                                 it: the sanitised system-wide value with the
#                                 user-visible fields, MIDR/MPIDR/REVIDR are
#                                 the CPU's own), "el0 cpu<N> offline"
#   kvm <REG> 0x<16 hex>          KVM_GET_ONE_REG of a fresh vCPU
#   kvm-cap <NAME> <n>            KVM_CHECK_EXTENSION
#   kvm-mmfr2-nv <n>              ID_AA64MMFR2_EL1.NV the host accepts in a vCPU
#   kvm-vcpu-el2 ok|<-errno>      vCPU creation with KVM_ARM_VCPU_HAS_EL2
#   "pac ..." and "vec ..."       (modes pac and vec) pointer authentication
#                                 and SVE/SME exercised on every CPU
#
# A user PAC is only 7 bits wide (bits 54:48, 48-bit VA with TBI), so the
# tool never judges one sample: "unsigned" means the pointer stayed unchanged
# with modifier 42 and 8 more, a "corrupt" child exits 3 only when all 4 wrong
# modifiers authenticated, and "reset KEY unchanged" means all 8 modifiers
# gave the old PAC again. The KVM guest uses fixed keys and modifiers with
# TCR_EL1.T0SZ=16 and TBI off (a 15-bit PAC), so its result is the same on
# every run of one algorithm.
#
# Register fields come from the Arm Architecture Reference Manual as the
# kernel encodes them in arch/arm64/tools/sysreg, EL0 visibility from the
# FTR_VISIBLE entries of arch/arm64/kernel/cpufeature.c, hwcaps from its
# arm64_elf_hwcaps table and their names from arch/arm64/kernel/cpuinfo.c,
# all at qcom-next e5860b907829.

# cpu_idregs_feature_table
# Print the FEAT_* decode table, one condition per line:
#   FEAT REG MSB LSB KIND MIN EL0 KVM
# KIND u unsigned, s signed (0xF is -1), i unsigned with 0xF meaning not
# implemented. A FEAT listed on several lines is present when any line holds.
# EL0 v: the kernel shows the field to user space, h: hidden. KVM k: a fresh
# vCPU carries the host value, m: KVM hides or caps it (sys_regs.c), so only a
# present value is evidence.
cpu_idregs_feature_table() {
    cat <<'CPU_IDREGS_FEATURES'
# FEAT REG MSB LSB KIND MIN EL0 KVM
FEAT_AES ID_AA64ISAR0_EL1 7 4 u 1 v k
FEAT_PMULL ID_AA64ISAR0_EL1 7 4 u 2 v k
FEAT_SHA1 ID_AA64ISAR0_EL1 11 8 u 1 v k
FEAT_SHA256 ID_AA64ISAR0_EL1 15 12 u 1 v k
FEAT_SHA512 ID_AA64ISAR0_EL1 15 12 u 2 v k
FEAT_CRC32 ID_AA64ISAR0_EL1 19 16 u 1 v k
FEAT_LSE ID_AA64ISAR0_EL1 23 20 u 2 v k
FEAT_LSE128 ID_AA64ISAR0_EL1 23 20 u 3 v k
FEAT_RDM ID_AA64ISAR0_EL1 31 28 u 1 v k
FEAT_SHA3 ID_AA64ISAR0_EL1 35 32 u 1 v k
FEAT_SM3 ID_AA64ISAR0_EL1 39 36 u 1 v k
FEAT_SM4 ID_AA64ISAR0_EL1 43 40 u 1 v k
FEAT_DotProd ID_AA64ISAR0_EL1 47 44 u 1 v k
FEAT_FHM ID_AA64ISAR0_EL1 51 48 u 1 v k
FEAT_FlagM ID_AA64ISAR0_EL1 55 52 u 1 v k
FEAT_FlagM2 ID_AA64ISAR0_EL1 55 52 u 2 v k
FEAT_TLBIOS ID_AA64ISAR0_EL1 59 56 u 1 h k
FEAT_TLBIRANGE ID_AA64ISAR0_EL1 59 56 u 2 h k
FEAT_RNG ID_AA64ISAR0_EL1 63 60 u 1 v k
FEAT_DPB ID_AA64ISAR1_EL1 3 0 u 1 v k
FEAT_DPB2 ID_AA64ISAR1_EL1 3 0 u 2 v k
FEAT_PAuth ID_AA64ISAR1_EL1 7 4 u 1 v k
FEAT_PAuth ID_AA64ISAR1_EL1 11 8 u 1 v k
FEAT_PAuth ID_AA64ISAR2_EL1 15 12 u 1 v k
FEAT_EPAC ID_AA64ISAR1_EL1 7 4 u 2 v k
FEAT_EPAC ID_AA64ISAR1_EL1 11 8 u 2 v k
FEAT_EPAC ID_AA64ISAR2_EL1 15 12 u 2 v k
FEAT_PAuth2 ID_AA64ISAR1_EL1 7 4 u 3 v k
FEAT_PAuth2 ID_AA64ISAR1_EL1 11 8 u 3 v k
FEAT_PAuth2 ID_AA64ISAR2_EL1 15 12 u 3 v k
FEAT_FPAC ID_AA64ISAR1_EL1 7 4 u 4 v k
FEAT_FPAC ID_AA64ISAR1_EL1 11 8 u 4 v k
FEAT_FPAC ID_AA64ISAR2_EL1 15 12 u 4 v k
FEAT_FPACCOMBINE ID_AA64ISAR1_EL1 7 4 u 5 v k
FEAT_FPACCOMBINE ID_AA64ISAR1_EL1 11 8 u 5 v k
FEAT_FPACCOMBINE ID_AA64ISAR2_EL1 15 12 u 5 v k
FEAT_PACQARMA5 ID_AA64ISAR1_EL1 7 4 u 1 v k
FEAT_PACIMP ID_AA64ISAR1_EL1 11 8 u 1 v k
FEAT_PACQARMA3 ID_AA64ISAR2_EL1 15 12 u 1 v k
FEAT_PAuth_Generic ID_AA64ISAR1_EL1 27 24 u 1 v k
FEAT_PAuth_Generic ID_AA64ISAR1_EL1 31 28 u 1 v k
FEAT_PAuth_Generic ID_AA64ISAR2_EL1 11 8 u 1 v k
FEAT_JSCVT ID_AA64ISAR1_EL1 15 12 u 1 v k
FEAT_FCMA ID_AA64ISAR1_EL1 19 16 u 1 v k
FEAT_LRCPC ID_AA64ISAR1_EL1 23 20 u 1 v k
FEAT_LRCPC2 ID_AA64ISAR1_EL1 23 20 u 2 v k
FEAT_LRCPC3 ID_AA64ISAR1_EL1 23 20 u 3 v k
FEAT_FRINTTS ID_AA64ISAR1_EL1 35 32 u 1 v k
FEAT_SB ID_AA64ISAR1_EL1 39 36 u 1 v k
FEAT_SPECRES ID_AA64ISAR1_EL1 43 40 u 1 h k
FEAT_BF16 ID_AA64ISAR1_EL1 47 44 u 1 v k
FEAT_EBF16 ID_AA64ISAR1_EL1 47 44 u 2 v k
FEAT_DGH ID_AA64ISAR1_EL1 51 48 u 1 v k
FEAT_I8MM ID_AA64ISAR1_EL1 55 52 u 1 v k
FEAT_XS ID_AA64ISAR1_EL1 59 56 u 1 h k
FEAT_LS64 ID_AA64ISAR1_EL1 63 60 u 1 v k
FEAT_WFxT ID_AA64ISAR2_EL1 3 0 u 2 v m
FEAT_RPRES ID_AA64ISAR2_EL1 7 4 u 1 v k
FEAT_MOPS ID_AA64ISAR2_EL1 19 16 u 1 v k
FEAT_HBC ID_AA64ISAR2_EL1 23 20 u 1 v k
FEAT_CONSTPACFIELD ID_AA64ISAR2_EL1 27 24 u 1 h m
FEAT_CLRBHB ID_AA64ISAR2_EL1 31 28 u 1 h k
FEAT_RPRFM ID_AA64ISAR2_EL1 51 48 u 1 v k
FEAT_CSSC ID_AA64ISAR2_EL1 55 52 u 1 v k
FEAT_EL2 ID_AA64PFR0_EL1 11 8 u 1 h m
FEAT_EL3 ID_AA64PFR0_EL1 15 12 u 1 h m
FEAT_FP ID_AA64PFR0_EL1 19 16 s 0 v k
FEAT_FP16 ID_AA64PFR0_EL1 19 16 s 1 v k
FEAT_AdvSIMD ID_AA64PFR0_EL1 23 20 s 0 v k
FEAT_RAS ID_AA64PFR0_EL1 31 28 u 1 h k
FEAT_RASv1p1 ID_AA64PFR0_EL1 31 28 u 2 h k
FEAT_RASv1p1 ID_AA64PFR1_EL1 15 12 u 1 h k
FEAT_SVE ID_AA64PFR0_EL1 35 32 u 1 v m
FEAT_SEL2 ID_AA64PFR0_EL1 39 36 u 1 h m
FEAT_MPAM ID_AA64PFR0_EL1 43 40 u 1 h m
FEAT_AMUv1 ID_AA64PFR0_EL1 47 44 u 1 h m
FEAT_AMUv1p1 ID_AA64PFR0_EL1 47 44 u 2 h m
FEAT_DIT ID_AA64PFR0_EL1 51 48 u 1 v k
FEAT_RME ID_AA64PFR0_EL1 55 52 u 1 h m
FEAT_CSV2 ID_AA64PFR0_EL1 59 56 u 1 h m
FEAT_CSV2_2 ID_AA64PFR0_EL1 59 56 u 2 h m
FEAT_CSV3 ID_AA64PFR0_EL1 63 60 u 1 h m
FEAT_BTI ID_AA64PFR1_EL1 3 0 u 1 v k
FEAT_SSBS ID_AA64PFR1_EL1 7 4 u 1 v k
FEAT_SSBS2 ID_AA64PFR1_EL1 7 4 u 2 v k
FEAT_MTE ID_AA64PFR1_EL1 11 8 u 1 v m
FEAT_MTE2 ID_AA64PFR1_EL1 11 8 u 2 v m
FEAT_MTE3 ID_AA64PFR1_EL1 11 8 u 3 v m
FEAT_SME ID_AA64PFR1_EL1 27 24 u 1 v m
FEAT_SME2 ID_AA64PFR1_EL1 27 24 u 2 v m
FEAT_RNG_TRAP ID_AA64PFR1_EL1 31 28 u 1 h m
FEAT_NMI ID_AA64PFR1_EL1 39 36 u 1 h m
FEAT_GCS ID_AA64PFR1_EL1 47 44 u 1 v m
FEAT_THE ID_AA64PFR1_EL1 51 48 u 1 h m
FEAT_SVE2 ID_AA64ZFR0_EL1 3 0 u 1 v m
FEAT_SVE2p1 ID_AA64ZFR0_EL1 3 0 u 2 v m
FEAT_SVE_AES ID_AA64ZFR0_EL1 7 4 u 1 v m
FEAT_SVE_PMULL128 ID_AA64ZFR0_EL1 7 4 u 2 v m
FEAT_SVE_BitPerm ID_AA64ZFR0_EL1 19 16 u 1 v m
FEAT_SVE_SHA3 ID_AA64ZFR0_EL1 35 32 u 1 v m
FEAT_SVE_SM4 ID_AA64ZFR0_EL1 43 40 u 1 v m
FEAT_F32MM ID_AA64ZFR0_EL1 55 52 u 1 v m
FEAT_F64MM ID_AA64ZFR0_EL1 59 56 u 1 v m
FEAT_SME_FA64 ID_AA64SMFR0_EL1 63 63 u 1 v m
FEAT_SME2p1 ID_AA64SMFR0_EL1 59 56 u 2 v m
FEAT_SME_F64F64 ID_AA64SMFR0_EL1 48 48 u 1 v m
FEAT_SME_I16I64 ID_AA64SMFR0_EL1 55 52 u 15 v m
FEAT_ExS ID_AA64MMFR0_EL1 47 44 u 1 h k
FEAT_FGT ID_AA64MMFR0_EL1 59 56 u 1 h k
FEAT_FGT2 ID_AA64MMFR0_EL1 59 56 u 2 h k
FEAT_ECV ID_AA64MMFR0_EL1 63 60 u 1 v k
FEAT_HAFDBS ID_AA64MMFR1_EL1 3 0 u 1 h k
FEAT_VMID16 ID_AA64MMFR1_EL1 7 4 u 2 h k
FEAT_VHE ID_AA64MMFR1_EL1 11 8 u 1 h k
FEAT_HPDS ID_AA64MMFR1_EL1 15 12 u 1 h k
FEAT_HPDS2 ID_AA64MMFR1_EL1 15 12 u 2 h k
FEAT_LOR ID_AA64MMFR1_EL1 19 16 u 1 h k
FEAT_PAN ID_AA64MMFR1_EL1 23 20 u 1 h k
FEAT_PAN2 ID_AA64MMFR1_EL1 23 20 u 2 h k
FEAT_PAN3 ID_AA64MMFR1_EL1 23 20 u 3 h k
FEAT_XNX ID_AA64MMFR1_EL1 31 28 u 1 h k
FEAT_TWED ID_AA64MMFR1_EL1 35 32 u 1 h k
FEAT_ETS2 ID_AA64MMFR1_EL1 39 36 u 2 h k
FEAT_HCX ID_AA64MMFR1_EL1 43 40 u 1 h k
FEAT_AFP ID_AA64MMFR1_EL1 47 44 u 1 v k
FEAT_nTLBPA ID_AA64MMFR1_EL1 51 48 u 1 h m
FEAT_TIDCP1 ID_AA64MMFR1_EL1 55 52 u 1 h k
FEAT_CMOW ID_AA64MMFR1_EL1 59 56 u 1 h m
FEAT_ECBHB ID_AA64MMFR1_EL1 63 60 u 1 h k
FEAT_TTCNP ID_AA64MMFR2_EL1 3 0 u 1 h k
FEAT_UAO ID_AA64MMFR2_EL1 7 4 u 1 h k
FEAT_LSMAOC ID_AA64MMFR2_EL1 11 8 u 1 h k
FEAT_IESB ID_AA64MMFR2_EL1 15 12 u 1 h k
FEAT_LVA ID_AA64MMFR2_EL1 19 16 u 1 h k
FEAT_CCIDX ID_AA64MMFR2_EL1 23 20 u 1 h m
FEAT_NV ID_AA64MMFR2_EL1 27 24 u 1 h m
FEAT_NV2 ID_AA64MMFR2_EL1 27 24 u 2 h m
FEAT_NV2 ID_AA64MMFR4_EL1 23 20 u 1 h m
FEAT_TTST ID_AA64MMFR2_EL1 31 28 u 1 h k
FEAT_LSE2 ID_AA64MMFR2_EL1 35 32 u 1 v k
FEAT_IDST ID_AA64MMFR2_EL1 39 36 u 1 h k
FEAT_S2FWB ID_AA64MMFR2_EL1 43 40 u 1 h k
FEAT_TTL ID_AA64MMFR2_EL1 51 48 u 1 h k
FEAT_EVT ID_AA64MMFR2_EL1 59 56 u 1 h k
FEAT_E0PD ID_AA64MMFR2_EL1 63 60 u 1 h k
FEAT_TCR2 ID_AA64MMFR3_EL1 3 0 u 1 h k
FEAT_SCTLR2 ID_AA64MMFR3_EL1 7 4 u 1 h k
FEAT_S1PIE ID_AA64MMFR3_EL1 11 8 u 1 h k
FEAT_S1POE ID_AA64MMFR3_EL1 19 16 u 1 v k
FEAT_PMUv3 ID_AA64DFR0_EL1 11 8 i 1 h m
FEAT_SPE ID_AA64DFR0_EL1 35 32 u 1 h m
FEAT_TRF ID_AA64DFR0_EL1 43 40 u 1 h m
FEAT_TRBE ID_AA64DFR0_EL1 47 44 u 1 h m
FEAT_BRBE ID_AA64DFR0_EL1 55 52 u 1 h m
CPU_IDREGS_FEATURES
}

# cpu_idregs_hwcap_table
# Print the hwcaps the kernel derives from one ID register field:
#   HWCAP REG MSB LSB KIND MIN NEEDS
# NEEDS names a hwcap that must also be set (sve, sme) or is "-". A hwcap on
# several lines is set when any line holds (paca, pacg).
cpu_idregs_hwcap_table() {
    cat <<'CPU_IDREGS_HWCAPS'
# HWCAP REG MSB LSB KIND MIN NEEDS
pmull ID_AA64ISAR0_EL1 7 4 u 2 -
aes ID_AA64ISAR0_EL1 7 4 u 1 -
sha1 ID_AA64ISAR0_EL1 11 8 u 1 -
sha2 ID_AA64ISAR0_EL1 15 12 u 1 -
sha512 ID_AA64ISAR0_EL1 15 12 u 2 -
crc32 ID_AA64ISAR0_EL1 19 16 u 1 -
atomics ID_AA64ISAR0_EL1 23 20 u 2 -
lse128 ID_AA64ISAR0_EL1 23 20 u 3 -
asimdrdm ID_AA64ISAR0_EL1 31 28 u 1 -
sha3 ID_AA64ISAR0_EL1 35 32 u 1 -
sm3 ID_AA64ISAR0_EL1 39 36 u 1 -
sm4 ID_AA64ISAR0_EL1 43 40 u 1 -
asimddp ID_AA64ISAR0_EL1 47 44 u 1 -
asimdfhm ID_AA64ISAR0_EL1 51 48 u 1 -
f16f32dot ID_AA64ISAR0_EL1 51 48 u 2 -
f16f32mm ID_AA64ISAR0_EL1 51 48 u 3 -
flagm ID_AA64ISAR0_EL1 55 52 u 1 -
flagm2 ID_AA64ISAR0_EL1 55 52 u 2 -
rng ID_AA64ISAR0_EL1 63 60 u 1 -
fprcvt ID_AA64ISAR3_EL1 31 28 u 1 -
fp ID_AA64PFR0_EL1 19 16 s 0 -
fphp ID_AA64PFR0_EL1 19 16 s 1 -
asimd ID_AA64PFR0_EL1 23 20 s 0 -
asimdhp ID_AA64PFR0_EL1 23 20 s 1 -
dit ID_AA64PFR0_EL1 51 48 u 1 -
fpmr ID_AA64PFR2_EL1 35 32 u 1 -
dcpop ID_AA64ISAR1_EL1 3 0 u 1 -
dcpodp ID_AA64ISAR1_EL1 3 0 u 2 -
jscvt ID_AA64ISAR1_EL1 15 12 u 1 -
fcma ID_AA64ISAR1_EL1 19 16 u 1 -
lrcpc ID_AA64ISAR1_EL1 23 20 u 1 -
ilrcpc ID_AA64ISAR1_EL1 23 20 u 2 -
lrcpc3 ID_AA64ISAR1_EL1 23 20 u 3 -
frint ID_AA64ISAR1_EL1 35 32 u 1 -
sb ID_AA64ISAR1_EL1 39 36 u 1 -
bf16 ID_AA64ISAR1_EL1 47 44 u 1 -
ebf16 ID_AA64ISAR1_EL1 47 44 u 2 -
dgh ID_AA64ISAR1_EL1 51 48 u 1 -
i8mm ID_AA64ISAR1_EL1 55 52 u 1 -
ls64 ID_AA64ISAR1_EL1 63 60 u 1 -
lut ID_AA64ISAR2_EL1 59 56 u 1 -
faminmax ID_AA64ISAR3_EL1 7 4 u 1 -
lsfe ID_AA64ISAR3_EL1 19 16 u 1 -
uscat ID_AA64MMFR2_EL1 35 32 u 1 -
svelut6 ID_AA64ISAR2_EL1 59 56 u 2 sve
sve ID_AA64PFR0_EL1 35 32 u 1 -
sve2p3 ID_AA64ZFR0_EL1 3 0 u 4 sve
sve2p2 ID_AA64ZFR0_EL1 3 0 u 3 sve
sve2p1 ID_AA64ZFR0_EL1 3 0 u 2 sve
sve2 ID_AA64ZFR0_EL1 3 0 u 1 sve
sveaes ID_AA64ZFR0_EL1 7 4 u 1 sve
svepmull ID_AA64ZFR0_EL1 7 4 u 2 sve
sveaes2 ID_AA64ZFR0_EL1 7 4 u 3 sve
svebitperm ID_AA64ZFR0_EL1 19 16 u 1 sve
sveb16b16 ID_AA64ZFR0_EL1 27 24 u 1 sve
svebfscale ID_AA64ZFR0_EL1 27 24 u 2 sve
sveb16mm ID_AA64ZFR0_EL1 27 24 u 3 sve
svebf16 ID_AA64ZFR0_EL1 23 20 u 1 sve
sveebf16 ID_AA64ZFR0_EL1 23 20 u 2 sve
svesha3 ID_AA64ZFR0_EL1 35 32 u 1 sve
svesm4 ID_AA64ZFR0_EL1 43 40 u 1 sve
svei8mm ID_AA64ZFR0_EL1 47 44 u 1 sve
svef32mm ID_AA64ZFR0_EL1 55 52 u 1 sve
svef64mm ID_AA64ZFR0_EL1 59 56 u 1 sve
svef16mm ID_AA64ZFR0_EL1 51 48 u 1 sve
sveeltperm ID_AA64ZFR0_EL1 15 12 u 1 sve
gcs ID_AA64PFR1_EL1 47 44 u 1 -
ssbs ID_AA64PFR1_EL1 7 4 u 2 -
bti ID_AA64PFR1_EL1 3 0 u 1 -
mte ID_AA64PFR1_EL1 11 8 u 2 -
mte3 ID_AA64PFR1_EL1 11 8 u 3 -
mtefar ID_AA64PFR2_EL1 11 8 u 1 -
ecv ID_AA64MMFR0_EL1 63 60 u 1 -
afp ID_AA64MMFR1_EL1 47 44 u 1 -
cssc ID_AA64ISAR2_EL1 55 52 u 1 -
cmpbr ID_AA64ISAR2_EL1 55 52 u 2 -
rprfm ID_AA64ISAR2_EL1 51 48 u 1 -
rpres ID_AA64ISAR2_EL1 7 4 u 1 -
wfxt ID_AA64ISAR2_EL1 3 0 u 2 -
mops ID_AA64ISAR2_EL1 19 16 u 1 -
hbc ID_AA64ISAR2_EL1 23 20 u 1 -
sme ID_AA64PFR1_EL1 27 24 u 1 -
smefa64 ID_AA64SMFR0_EL1 63 63 u 1 sme
smelut6 ID_AA64SMFR0_EL1 61 61 u 1 sme
smelutv2 ID_AA64SMFR0_EL1 60 60 u 1 sme
sme2p3 ID_AA64SMFR0_EL1 59 56 u 4 sme
sme2p2 ID_AA64SMFR0_EL1 59 56 u 3 sme
sme2p1 ID_AA64SMFR0_EL1 59 56 u 2 sme
sme2 ID_AA64SMFR0_EL1 59 56 u 1 sme
smei16i64 ID_AA64SMFR0_EL1 55 52 u 15 sme
smef64f64 ID_AA64SMFR0_EL1 48 48 u 1 sme
smei16i32 ID_AA64SMFR0_EL1 47 44 u 5 sme
smeb16b16 ID_AA64SMFR0_EL1 43 43 u 1 sme
smef16f16 ID_AA64SMFR0_EL1 42 42 u 1 sme
smef8f16 ID_AA64SMFR0_EL1 41 41 u 1 sme
smef8f32 ID_AA64SMFR0_EL1 40 40 u 1 sme
smei8i32 ID_AA64SMFR0_EL1 39 36 u 15 sme
smef16f32 ID_AA64SMFR0_EL1 35 35 u 1 sme
smeb16f32 ID_AA64SMFR0_EL1 34 34 u 1 sme
smebi32i32 ID_AA64SMFR0_EL1 33 33 u 1 sme
smef32f32 ID_AA64SMFR0_EL1 32 32 u 1 sme
smesf8fma ID_AA64SMFR0_EL1 30 30 u 1 sme
smesf8dp4 ID_AA64SMFR0_EL1 29 29 u 1 sme
smesf8dp2 ID_AA64SMFR0_EL1 28 28 u 1 sme
smesbitperm ID_AA64SMFR0_EL1 25 25 u 1 sme
smeaes ID_AA64SMFR0_EL1 24 24 u 1 sme
smesfexpa ID_AA64SMFR0_EL1 23 23 u 1 sme
smestmop ID_AA64SMFR0_EL1 16 16 u 1 sme
smesmop4 ID_AA64SMFR0_EL1 0 0 u 1 sme
f8cvt ID_AA64FPFR0_EL1 31 31 u 1 -
f8fma ID_AA64FPFR0_EL1 30 30 u 1 -
f8dp4 ID_AA64FPFR0_EL1 29 29 u 1 -
f8dp2 ID_AA64FPFR0_EL1 28 28 u 1 -
f8mm8 ID_AA64FPFR0_EL1 27 27 u 1 -
f8mm4 ID_AA64FPFR0_EL1 26 26 u 1 -
f16mm ID_AA64FPFR0_EL1 15 15 u 1 -
f8e4m3 ID_AA64FPFR0_EL1 1 1 u 1 -
f8e5m2 ID_AA64FPFR0_EL1 0 0 u 1 -
poe ID_AA64MMFR3_EL1 19 16 u 1 -
paca ID_AA64ISAR1_EL1 7 4 u 1 -
paca ID_AA64ISAR1_EL1 11 8 u 1 -
paca ID_AA64ISAR2_EL1 15 12 u 1 -
pacg ID_AA64ISAR1_EL1 27 24 u 1 -
pacg ID_AA64ISAR1_EL1 31 28 u 1 -
pacg ID_AA64ISAR2_EL1 11 8 u 1 -
CPU_IDREGS_HWCAPS
}

# cpu_idregs_cpucap_table
# Print "FEAT|<ERE>" for system capabilities the kernel logs as
# "CPU features: detected: <description>" (cpufeature.c .desc). A detected
# capability means the sanitised ID registers hold that feature. Per-CPU
# capabilities (ARM64_CPUCAP_WEAK_LOCAL_CPU_FEATURE: hardware dirty bit
# management, AMU) are not listed: the kernel logs them "on CPU<list>" when
# only some CPUs have them, while the sanitised field is the lowest value.
cpu_idregs_cpucap_table() {
    cat <<'CPU_IDREGS_CPUCAPS'
FEAT_PAuth|Address authentication \(
FEAT_PAuth_Generic|Generic authentication \(
FEAT_PAN|Privileged Access Never$
FEAT_PAN3|Enhanced Privileged Access Never
FEAT_LSE|LSE atomic instructions
FEAT_VHE|Virtualization Host Extensions
FEAT_TTCNP|Common not Private translations
FEAT_RAS|RAS Extension Support
FEAT_RASv1p1|RASv1p1 Extension Support
FEAT_BTI|Branch Target Identification
FEAT_SB|Speculation barrier \(SB\)
FEAT_E0PD|E0PD
FEAT_RNG|Random Number Generator
FEAT_S2FWB|Stage-2 Force Write-Back
FEAT_EVT|Enhanced Virtualization Traps
FEAT_WFxT|WFx with timeout
FEAT_SVE|Scalable Vector Extension
FEAT_SME|Scalable Matrix Extension
FEAT_SME2|SME2
FEAT_MTE2|Memory Tagging Extension
FEAT_ECV|Enhanced Counter Virtualization$
FEAT_CRC32|CRC32 instructions
FEAT_DIT|Data independent timing control \(DIT\)
FEAT_SSBS|Speculative Store Bypassing Safe \(SSBS\)
FEAT_FGT|Fine Grained Traps$
FEAT_FGT2|Fine Grained Traps 2
FEAT_TLBIRANGE|TLB range maintenance instructions
FEAT_LRCPC|RCpc load-acquire \(LDAPR\)
FEAT_MOPS|Memory Copy and Memory Set instructions
FEAT_GCS|Guarded Control Stack \(GCS\)
FEAT_TTL|ARMv8.4 Translation Table Level
FEAT_HCX|HCRX_EL2 register
FEAT_XNX|XNX
FEAT_MPAM|Memory Partitioning And Monitoring$
FEAT_S1PIE|Stage-1 Permission Indirection Extension
FEAT_S1POE|Stage-1 Permission Overlay Extension
FEAT_LVA|52-bit Virtual Addressing \(LVA\)
FEAT_SCTLR2|SCTLR2
FEAT_NV2|Nested Virtualization Support
FEAT_PMUv3|PMUv3
CPU_IDREGS_CPUCAPS
}

# Shared awk functions: idregs_field(hex, msb, lsb, kind) decodes a field of a
# 16-digit lower-case hex value without bitwise operators, which BusyBox awk
# may lack.
CPU_IDREGS_AWK='
function idregs_pow2(n,    r) { r = 1; while (n-- > 0) r *= 2; return r }
function idregs_field(hex, msb, lsb, kind,    v, b, d) {
    v = 0
    for (b = msb; b >= lsb; b--) {
        d = index("0123456789abcdef", substr(hex, 16 - int(b / 4), 1)) - 1
        v = v * 2 + int(d / idregs_pow2(b % 4)) % 2
    }
    if (kind == "s" && v >= idregs_pow2(msb - lsb))
        v -= idregs_pow2(msb - lsb + 1)
    if (kind == "i" && v == 15)
        v = 0
    return v
}
function idregs_hex(text,    h) {
    h = tolower(text)
    sub(/^0x/, "", h)
    while (length(h) < 16)
        h = "0" h
    return h
}
'

# cpu_idregs_run <tool> <mode> <output> <timeout-seconds>
# Run the tool (mode "-" for the default el0 and kvm views) into <output> and
# require the "idregs 1" format line first. Prints the command line before it
# runs. Returns the tool status, 124 on timeout, or 3 when the output does not
# start with the known format line.
cpu_idregs_run() {
    cir_tool=$1
    cir_mode=$2
    cir_out=$3
    cir_timeout=$4
    if [ "$cir_mode" = - ]; then
        log_info "Running: $cir_tool >$cir_out (timeout ${cir_timeout}s)"
        run_with_bounded_timeout "$cir_timeout" "$cir_tool" >"$cir_out" 2>&1
    else
        log_info "Running: $cir_tool $cir_mode >$cir_out (timeout ${cir_timeout}s)"
        run_with_bounded_timeout "$cir_timeout" "$cir_tool" "$cir_mode" >"$cir_out" 2>&1
    fi
    cir_status=$?
    [ "$cir_status" -eq 0 ] || return "$cir_status"
    [ "$(head -n 1 "$cir_out")" = "idregs 1" ] || return 3
    return 0
}

# cpu_idregs_el0_consistency <idregs-output>
# Print one line per ID_AA64 register whose EL0 value differs between CPUs,
# "<REG> cpuA=0x... cpuB=0x...". Prints nothing when every CPU agrees.
cpu_idregs_el0_consistency() {
    awk '$1 == "el0" && $3 ~ /^ID_AA64/ && $4 ~ /^0x/ {
            if (!($3 in first)) { first[$3] = $4; at[$3] = $2; next }
            if ($4 != first[$3] && !($3 in bad)) { bad[$3] = 1; print $3, at[$3] "=" first[$3], $2 "=" $4 }
        }' "$1"
}

# cpu_idregs_decode <idregs-output> <output>
# Decode the FEAT_* table against the EL0 view of cpu0 and the KVM view (with
# the probed ID_AA64MMFR2_EL1.NV merged in). Writes one line per FEAT:
#   present|absent|unknown FEAT el0=y|n kvm=y|n REG.FIELD-bits>=MIN|...
# present: a view shows it. absent: every condition is in a view that can show
# its field and none does. unknown: otherwise (a hidden field without KVM).
cpu_idregs_decode() {
    cpu_idregs_feature_table | awk "$CPU_IDREGS_AWK"'
        FNR == NR {
            if ($0 ~ /^#/ || NF < 8) next
            n++; F[n] = $1; R[n] = $2; M[n] = $3; L[n] = $4; K[n] = $5; N[n] = $6; V[n] = $7; Q[n] = $8
            next
        }
        $1 == "el0" && $2 == "cpu0" && $4 ~ /^0x/ { el0[$3] = idregs_hex($4) }
        $1 == "kvm" && $3 ~ /^0x/ { kvm[$2] = idregs_hex($3) }
        $1 == "kvm-mmfr2-nv" && $2 ~ /^[0-9]+$/ { nv = $2 + 0; probed = 1 }
        END {
            if (probed && ("ID_AA64MMFR2_EL1" in kvm)) {
                h = kvm["ID_AA64MMFR2_EL1"]
                # NV is bits 27:24, hex digit 10 from the left.
                kvm["ID_AA64MMFR2_EL1"] = substr(h, 1, 9) sprintf("%x", nv) substr(h, 11)
            }
            for (i = 1; i <= n; i++) {
                f = F[i]
                if (!(f in seen)) { seen[f] = 1; order[++m] = f; allknown[f] = 1 }
                e = (R[i] in el0) && idregs_field(el0[R[i]], M[i], L[i], K[i]) >= N[i]
                k = (R[i] in kvm) && idregs_field(kvm[R[i]], M[i], L[i], K[i]) >= N[i]
                if (e) pe[f] = 1
                if (k) pk[f] = 1
                nvrow = (R[i] == "ID_AA64MMFR2_EL1" && M[i] == 27 && probed)
                known = (V[i] == "v" && (R[i] in el0)) || ((R[i] in kvm) && (Q[i] == "k" || nvrow))
                if (!known) allknown[f] = 0
                cite[f] = cite[f] (cite[f] == "" ? "" : "|") R[i] "." M[i] ":" L[i] ">=" N[i]
            }
            for (j = 1; j <= m; j++) {
                f = order[j]
                s = (f in pe || f in pk) ? "present" : (allknown[f] ? "absent" : "unknown")
                printf "%s %s el0=%s kvm=%s %s\n", s, f, (f in pe) ? "y" : "n", (f in pk) ? "y" : "n", cite[f]
            }
        }' - "$1" >"$2"
}

# cpu_idregs_feature_state <decode-output> <FEAT>
# Print present, absent, unknown or "missing" (not in the table).
cpu_idregs_feature_state() {
    awk -v f="$2" '$2 == f { print $1; found = 1; exit } END { if (!found) print "missing" }' "$1"
}

# cpu_idregs_erratum_hidden <cpucaps-file> <idregs-output> <decode-output>
# Some errata make the kernel clear a field from the EL0 view only
# (user_feature_fixup, cpufeature.c): "ARM erratum 2658417" hides BF16 and
# "SSBS not fully self-synchronizing" hides SSBS. <cpucaps-file> holds the
# "CPU features: detected: ..." lines. Without a KVM view (no "kvm <REG>"
# line in <idregs-output>) such a feature decoded absent cannot be judged, so
# its state in <decode-output> becomes "hidden". Prints one line per rewrite:
# "<FEAT> hidden by '<erratum>'".
cpu_idregs_erratum_hidden() {
    awk '$1 == "kvm" && $3 ~ /^0x/ { found = 1; exit } END { exit !found }' "$2" && return 0
    while IFS='|' read -r ciheh_erratum ciheh_feats; do
        grep -Fq "CPU features: detected: $ciheh_erratum" "$1" 2>/dev/null || continue
        for ciheh_f in $ciheh_feats; do
            awk -v f="$ciheh_f" '$2 == f && $1 == "absent" { found = 1 } END { exit !found }' "$3" || continue
            awk -v f="$ciheh_f" '$2 == f && $1 == "absent" { $1 = "hidden" } { print }' "$3" >"$3.tmp" &&
                mv "$3.tmp" "$3"
            printf "%s hidden by '%s'\n" "$ciheh_f" "$ciheh_erratum"
        done
    done <<'CPU_IDREGS_ERRATA'
ARM erratum 2658417|FEAT_BF16 FEAT_EBF16
SSBS not fully self-synchronizing|FEAT_SSBS FEAT_SSBS2
CPU_IDREGS_ERRATA
}

# cpu_idregs_ptrauth_pairs <idregs-output>
# Print "apa=N gpa=N api=N gpi=N apa3=N gpa3=N" from the EL0 view of cpu0 as
# kvm_has_full_ptr_auth (arch/arm64/kvm/arm.c) reads them: an address field is
# 1 when nonzero, a generic field when it is exactly 1 (IMP).
cpu_idregs_ptrauth_pairs() {
    awk "$CPU_IDREGS_AWK"'
        $1 == "el0" && $2 == "cpu0" && $4 ~ /^0x/ { r[$3] = idregs_hex($4) }
        END {
            i1 = r["ID_AA64ISAR1_EL1"]; i2 = r["ID_AA64ISAR2_EL1"]
            if (i1 == "") i1 = "0000000000000000"
            if (i2 == "") i2 = "0000000000000000"
            printf "apa=%d gpa=%d api=%d gpi=%d apa3=%d gpa3=%d\n",
                (idregs_field(i1, 7, 4, "u") > 0), (idregs_field(i1, 27, 24, "u") == 1),
                (idregs_field(i1, 11, 8, "u") > 0), (idregs_field(i1, 31, 28, "u") == 1),
                (idregs_field(i2, 15, 12, "u") > 0), (idregs_field(i2, 11, 8, "u") == 1)
        }' "$1"
}

# cpu_cpuinfo_hwcaps [cpuinfo-file]
# Print "<cpu-list>: <hwcaps>" for each distinct Features line of
# /proc/cpuinfo, with the processors that report it.
cpu_cpuinfo_hwcaps() {
    awk -F': *' '/^processor[[:space:]]*:/ { p = $2 }
        /^Features[[:space:]]*:/ { if (!($2 in s)) o[++n] = $2; s[$2] = s[$2] (s[$2] == "" ? "" : ",") p }
        END { for (i = 1; i <= n; i++) print s[o[i]] ": " o[i] }' "${1:-/proc/cpuinfo}"
}

# cpu_idregs_hwcap_mismatches <idregs-output> <hwcap-list>
# Compare the hwcaps the EL0 view of cpu0 implies (cpu_idregs_hwcap_table)
# with <hwcap-list>, the space separated hwcaps the kernel reports. Prints
# "reported-without-field <hwcap> <REG bits>=<value> needs >=<MIN>" and
# "field-without-hwcap <hwcap> <REG bits>=<value>" lines, nothing on agreement.
cpu_idregs_hwcap_mismatches() {
    cpu_idregs_hwcap_table | awk -v list="$2" "$CPU_IDREGS_AWK"'
        FNR == NR {
            if ($0 ~ /^#/ || NF < 7) next
            n++; H[n] = $1; R[n] = $2; M[n] = $3; L[n] = $4; K[n] = $5; N[n] = $6; D[n] = $7
            next
        }
        $1 == "el0" && $2 == "cpu0" && $4 ~ /^0x/ { el0[$3] = idregs_hex($4) }
        END {
            c = split(list, w, /[[:space:]]+/)
            for (i = 1; i <= c; i++) if (w[i] != "") have[w[i]] = 1
            for (i = 1; i <= n; i++) {
                if (!(R[i] in el0)) continue
                v = idregs_field(el0[R[i]], M[i], L[i], K[i])
                h = H[i]
                if (!(h in seen)) { seen[h] = 1; order[++m] = h }
                ev[h] = ev[h] (ev[h] == "" ? "" : "|") R[i] "." M[i] ":" L[i] "=" v
                need[h] = need[h] (need[h] == "" ? "" : "|") ">=" N[i]
                if (v >= N[i] && (D[i] == "-" || D[i] in have)) implied[h] = 1
            }
            for (j = 1; j <= m; j++) {
                h = order[j]
                if ((h in have) && !(h in implied)) print "reported-without-field", h, ev[h], "needs", need[h]
                if (!(h in have) && (h in implied)) print "field-without-hwcap", h, ev[h]
            }
        }' - "$1"
}

# cpu_idregs_select_tool <explicit-file> <staged-directory>
# Select idregs-arm64: the explicit file, the installed command, then the
# staged copy (test_resolve_staged_executable). Sets CPU_IDREGS_TOOL and, on a
# nonzero return, CPU_IDREGS_REASON. Returns 0 when selected, 1 when no copy
# exists (SKIP: no image ships the tool), 2 for an unusable explicit or staged
# file (FAIL).
# shellcheck disable=SC2034 # CPU_IDREGS_* are read by the suite runners.
cpu_idregs_select_tool() {
    CPU_IDREGS_TOOL=""
    CPU_IDREGS_REASON=""
    cist_status=0
    CPU_IDREGS_TOOL=$(test_resolve_staged_executable idregs-arm64 "$1" "$2") || cist_status=$?
    case "$cist_status" in
        0)
            # The helper ran in a subshell, so derive its TEST_STAGED_SOURCE.
            if [ -n "$1" ]; then
                TEST_STAGED_SOURCE=explicit
            elif [ "$(command -v idregs-arm64 2>/dev/null)" = "$CPU_IDREGS_TOOL" ]; then
                TEST_STAGED_SOURCE=installed
            else
                TEST_STAGED_SOURCE=staged
            fi
            log_info "idregs-arm64: $CPU_IDREGS_TOOL (source=$TEST_STAGED_SOURCE)"
            if command -v sha256sum >/dev/null 2>&1; then
                log_info "idregs-arm64 sha256: $(sha256sum "$CPU_IDREGS_TOOL" 2>/dev/null | awk '{print $1}')"
            fi
            return 0
            ;;
        1)
            CPU_IDREGS_REASON="idregs-arm64 is not installed${2:+ and not staged in $2}: no image ships it, pass --binary PATH (YAML BINARY) or --binary-dir DIR (YAML APP_FALLBACK_DIR) with the operator-built static ARM64 idregs-arm64; LAVA PR validation stages it in /home/testkit-media/tools/Kernel"
            return 1
            ;;
    esac
    CPU_IDREGS_REASON="The selected idregs-arm64 (${1:-${2:+$2/idregs-arm64}}) is not a readable nonempty file or cannot be made executable"
    return 2
}

# cpu_idregs_pac_el0_problems <pac-output>
# Check "idregs pac" EL0 lines on every CPU and print one line per problem,
# prefixed by its check: roundtrip, fault, cpus, reset or hwcap. A sign line
# is "pac cpuN KEY sign 0x.. auth 0x.. ok|unsigned|auth-mismatch"; the four
# address keys must authenticate back and sign at least once, APGA must give
# a nonzero PAC, a wrong modifier must fault with SIGILL (FEAT_FPAC) or
# SIGSEGV, every CPU must give the same PACs, PR_PAC_RESET_KEYS must change
# all five keys and both hwcaps must be set. Prints nothing when all hold.
cpu_idregs_pac_el0_problems() {
    awk '
        $1 != "pac" { next }
        $2 ~ /^cpu[0-9]+$/ && $3 == "roundtrip" { print "roundtrip: " $2 " the sign/auth child ended with " $4 " " $5 }
        $2 ~ /^cpu[0-9]+$/ && $4 == "sign" {
            cpus[$2] = 1; signs++
            if ($8 == "auth-mismatch") print "roundtrip: " $2 " " $3 " signed " $5 " but authenticated to " $7
            if ($8 == "ok") signed[$3] = 1
            if (!($3 in keys)) { keys[$3] = 1; nkeys++ }
            if (($3 in pac) && pac[$3] != $5) print "cpus: " $3 " signs " $5 " on " $2 " but " pac[$3] " on " where[$3]
            if (!($3 in pac)) { pac[$3] = $5; where[$3] = $2 }
        }
        $2 ~ /^cpu[0-9]+$/ && $3 == "APGA" {
            ga++
            if ($6 != "ok") print "roundtrip: " $2 " APGA PACGA gave " $5 " (no PAC in the upper 32 bits)"
            if (("APGA" in pac) && pac["APGA"] != $5) print "cpus: APGA gives " $5 " on " $2 " but " pac["APGA"] " on " where["APGA"]
            if (!("APGA" in pac)) { pac["APGA"] = $5; where["APGA"] = $2 }
        }
        $2 ~ /^cpu[0-9]+$/ && $4 == "corrupt" {
            faults++
            if ($5 != "signal" || ($6 != 4 && $6 != 11)) print "fault: " $2 " " $3 " with a wrong modifier ended with " $5 " " $6 ", expected SIGILL (4) or SIGSEGV (11)"
        }
        $2 == "reset" && NF == 4 && $4 ~ /^[0-9-]+$/ { print "reset: the PR_PAC_RESET_KEYS child ended with " $3 " " $4 }
        $2 == "reset" && ($4 == "changed" || $4 == "unchanged") { resets++; if ($4 != "changed") print "reset: " $3 " unchanged after PR_PAC_RESET_KEYS" }
        $2 == "hwcap" { hw = 1; if ($4 != 1 || $6 != 1) print "hwcap: paca=" $4 " pacg=" $6 ", both must be 1" }
        END {
            if (!signs) print "roundtrip: no CPU reported a sign/auth result"
            for (k in keys) if (!(k in signed)) print "roundtrip: " k " never changed the pointer on any CPU (keys not enabled?)"
            if (signs && nkeys != 4) print "roundtrip: " nkeys + 0 " address keys reported, expected APIA APIB APDA APDB"
            if (!ga) print "roundtrip: no APGA result"
            if (!faults) print "fault: no wrong-modifier result"
            if (resets != 5) print "reset: " resets + 0 " of 5 keys reported after PR_PAC_RESET_KEYS"
            if (!hw) print "hwcap: no hwcap line"
        }' "$1"
}

# cpu_idregs_pac_not_exposed_problems <pac-output>
# Without FEAT_PAuth in the ID view no hwcap may be set and no CPU may sign
# (a CPU with PAuth runs PAC instructions in the HINT space as NOPs, one
# without takes SIGILL). Prints one line per problem.
cpu_idregs_pac_not_exposed_problems() {
    awk '$1 == "pac" && $2 == "hwcap" && ($4 != 0 || $6 != 0) { print "hwcap: paca=" $4 " pacg=" $6 " without FEAT_PAuth in the ID view" }
        $1 == "pac" && $2 ~ /^cpu[0-9]+$/ && $4 == "sign" && $8 == "ok" { print "sign: " $2 " " $3 " signed " $5 " without FEAT_PAuth in the ID view" }' "$1"
}

# cpu_idregs_pac_guest_problems <pac-output> <ptrauth|noptrauth>
# Check one "idregs pac" KVM guest. The guest runs at EL1 with the MMU off,
# programs its keys and signs the pointer 0x80000000 with each address key,
# authenticates it back and with a wrong modifier, then PACGA. ptrauth (vCPU
# with the ptrauth features): every sign changes the pointer, auth restores
# it, the wrong modifier does not, PACGA is nonzero, and any exception is an
# FPAC fault (ESR EC 0x1c). noptrauth: nothing is signed and the guest takes
# UNDEFs (ESR EC 0). Prints one line per problem.
cpu_idregs_pac_guest_problems() {
    awk -v tag="kvm-$2" -v mode="$2" '
        $1 != "pac" || $2 != tag { next }
        $3 == "vcpu" || $3 == "memory" || $3 == "run" || $3 == "exit" { print "setup: " $3 " " $4 }
        mode == "ptrauth" && $4 == "sign" && $5 == "0x0000000080000000" { print "sign: " $3 " left the pointer unsigned" }
        mode == "ptrauth" && $4 == "auth" && $5 != "0x0000000080000000" { print "auth: " $3 " authenticated to " $5 }
        mode == "ptrauth" && $4 == "wrong" && $5 == "0x0000000080000000" { print "wrong: " $3 " authenticated with a wrong modifier" }
        mode == "ptrauth" && $3 == "APGA" && $5 ~ /^0x00000000/ { print "sign: PACGA gave " $5 }
        mode == "noptrauth" && $4 == "sign" && $5 != "0x0000000080000000" { print "sign: " $3 " signed " $5 " in a vCPU without ptrauth" }
        $3 == "done" { done = $4; exc = $6; esr = $8 }
        END {
            if (done == "") { print "setup: the guest reported no result"; exit }
            if (done != 1) print "setup: the guest did not finish (done=" done ")"
            if (mode == "ptrauth" && exc > 0 && esr !~ /^0x7[0-3]/) print "exception: " exc " exceptions, last ESR " esr " is not an FPAC fault (EC 0x1c)"
            if (mode == "noptrauth" && (exc == 0 || esr !~ /^0x2000000$/)) print "exception: " exc " exceptions, last ESR " esr ", expected UNDEF (ESR 0x2000000)"
        }' "$1"
}

# cpu_idregs_vec_value <vec-output> <key>
# Print a value of the "vec hwcap" or "vec prctl" line: sve, sve2, sme, sme2,
# sve-vl or sme-vl.
cpu_idregs_vec_value() {
    awk -v k="$2" '$1 == "vec" && ($2 == "hwcap" || $2 == "prctl") { for (i = 3; i < NF; i += 2) if ($i == k) print $(i + 1) }' "$1"
}

# cpu_idregs_vec_cpus <vec-output> <rdvl|rdsvl>
# Print "<cpu> <exit|signal> <code> <length>" per CPU for RDVL or RDSVL.
cpu_idregs_vec_cpus() {
    awk -v x="$2" '$1 == "vec" && $3 == x { print $2, $4, $5, $7 }' "$1"
}
