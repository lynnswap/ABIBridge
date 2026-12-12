#if !defined(__LP64__)
#error "ABIBridge requires a 64-bit ABI"
#elif !defined(__aarch64__)
// Xcode can compile x86_64 package slices even for apps that exclude them.
// Reject those slices at link time and keep the reference through -dead_strip.
.section __DATA,__abibridge_arch,regular,no_dead_strip
.p2align 3
    .quad _ABIBridge_supports_only_arm64_arm64e
#endif
