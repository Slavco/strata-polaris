// ROCm 5.7 compat shim for Strata's wave64 (gfx906-style) backend, needed because that backend was
// written against HIP 7.14. Force-included first (-include), so it precedes every Strata header.
//   * ROCm 5.7's HIP headers do not define __forceinline__ (CUDA does; HIP 7.x does)
//   * <cstdint> is no longer pulled in transitively by the HIP wrapper on 5.7
#pragma once
#include <cstdint>
#include <cstddef>
#ifndef __forceinline__
#define __forceinline__ __attribute__((always_inline)) inline
#endif

// --- names that HIP / hipBLAS 1.x (ROCm 5.7) does not have but the wave64 backend uses ---------
// These are textual macros, so they expand at the use site, after the real headers are included.
#ifndef cudaErrorInvalidValue
#define cudaErrorInvalidValue hipErrorInvalidValue
#endif
#ifndef cudaDeviceGetPCIBusId
#define cudaDeviceGetPCIBusId hipDeviceGetPCIBusId
#endif
#ifndef cudaDevP2PAttrNativeAtomicSupported
#define cudaDevP2PAttrNativeAtomicSupported hipDevP2PAttrNativeAtomicSupported
#endif
// hipBLAS 2.x has HIPBLAS_COMPUTE_32F; hipBLAS 1.x (ROCm 5.7) names the same thing HIPBLAS_R_32F
// and hipblasGemmEx() takes a hipblasDatatype_t. Same mapping Strata's wave32 shim uses
// (engine/include/strata/hip_compat/cublas_v2.h: "#define CUBLAS_COMPUTE_32F HIPBLAS_R_32F").
#ifndef HIPBLAS_COMPUTE_32F
#define HIPBLAS_COMPUTE_32F HIPBLAS_R_32F
#endif
// hipBLAS 1.x (ROCm 5.7): hipblasGemmEx() takes hipblasDatatype_t, not the unified hipDataType that
// ROCm 6+ introduced. These pre-empt engine/include/strata/platform/hip_compat/cublas_v2.h, whose
// CUDA_R_* -> HIP_R_* mapping is only valid on hipBLAS 2.x. (HIPBLAS_R_16B is 5.x's bfloat16.)
#ifndef CUDA_R_32F
#define CUDA_R_32F HIPBLAS_R_32F
#endif
#ifndef CUDA_R_16F
#define CUDA_R_16F HIPBLAS_R_16F
#endif
#ifndef CUDA_R_16BF
#define CUDA_R_16BF HIPBLAS_R_16B
#endif
#ifndef cudaDeviceGetP2PAttribute
#define cudaDeviceGetP2PAttribute hipDeviceGetP2PAttribute
#endif
// 0.1.79 (merged upstream) added a Strix Halo (gfx1151) check in src/kernels/cuda/qsa_select.cu that
// reads cudaDevAttrIntegrated. platform/hip_compat/strata_hip.h maps cudaDeviceGetAttribute() but not
// this enum name. HIP 5.7 has hipDeviceAttributeIntegrated; on an RX 580 it reads 0 (discrete), so the
// Strix-Halo path correctly stays off.
#ifndef cudaDevAttrIntegrated
#define cudaDevAttrIntegrated hipDeviceAttributeIntegrated
#endif
// platform/hip_compat/strata_hip.h does not name this one; src/core/session.cpp uses it for the
// Gated-DeltaNet deferred-head table.
#ifndef cudaMemset2DAsync
#define cudaMemset2DAsync hipMemset2DAsync
#endif
