//! Machine-reported memory access faults.

bitflags::bitflags! {
    /// Access information reported by a CPU page-fault trap.
    #[derive(Clone, Copy, Debug, PartialEq, Eq)]
    pub struct PageFaultFlags: usize {
        /// The faulting access was a read.
        const READ = 1 << 0;
        /// The faulting access was a write.
        const WRITE = 1 << 1;
        /// The faulting access was an instruction fetch.
        const EXECUTE = 1 << 2;
        /// The fault came from a less-privileged user context.
        const USER = 1 << 3;
        /// The fault was a protection-key violation (`PKRU` denied the key).
        ///
        /// The page itself is mapped and satisfies the VMA's permissions, so
        /// the address-space fault path cannot resolve it; it must reach the
        /// task as `SIGSEGV` instead of being retried.
        const PROTECTION_KEY = 1 << 4;
    }
}
