.. meta::
  :description: Learn how to run tests with CMake in ROCm XIO
  :keywords: ROCm, documentation, CMake, testing, XIO

.. _testing:

******************
Run ROCm XIO tests
******************

ROCm XIO uses `CTest`_ with CMake presets, label-based filtering,
hardware fixture setup, and runtime skip detection. This topic
explains how to run tests, what labels and presets exist, and how
hardware-gated tests behave when the required NIC or GPU is absent.

Prerequisites
=============

Build with testing enabled (the ``default`` preset does this automatically):

.. code-block:: bash

   cmake --preset default
   cmake --build --preset default

CMake test presets
==================

The project provides six test presets in ``CMakePresets.json``:

=================  ==============================  ================
Preset             Description                     Hardware
=================  ==============================  ================
``unit``           CPU-only unit tests             CPU-only
``system``         System tests (emulation)        GPU-only
``hardware``       Hardware integration tests      GPU + RDMA NIC
``sweep``          Multi-seed loopback sweep       GPU + RDMA NIC
``integration``    Install-integration examples    CPU-only
``all``            All tests                       Varies
=================  ==============================  ================

Run a preset:

.. code-block:: bash

   ctest --preset unit
   ctest --preset hardware
   ctest --preset sweep

Or equivalently, without presets:

.. code-block:: bash

   ctest --test-dir build -V -L "unit" \
     --parallel --output-on-failure

Test labels
===========

Every test carries one or more CTest labels for filtering with
``ctest -L <label>``:

============  =========================================
Label         Definition
============  =========================================
``unit``      CPU-only, no GPU or NIC (runs in CI)
``system``    Needs a `HIP-capable GPU`_
``hardware``  Needs a GPU and a specific RDMA NIC
``sweep``     Parameterized multi-seed loopback runs
``stress``    Long-running (timeout: 600 seconds)
``rdma``      RDMA-related test
``common``    Common library utilities
``scripts``   Shell-script syntax checks
``fixture``   CTest fixture (setup/teardown)
``micro``     Emulated GPU in containers, no hardware
============  =========================================

.. _HIP-capable GPU: https://rocm.docs.amd.com/projects/install-on-linux/en/latest/reference/system-requirements.html#supported-gpus

Combine labels to narrow the scope:

.. code-block:: bash

   ctest --test-dir build -L "unit" -L "rdma"

Test inventory
==============

Unit tests (CPU-only)
---------------------

These run in CI without hardware:

- ``test-data-pattern`` -- LFSR data pattern generation and verification
- ``test-xio-env`` -- environment parsing and cached log-level helpers
- ``test-xio-cli-options`` -- ``xio-tester`` CLI option registration,
  validation, and SDMA subcommand detection
- ``test-rdma-config`` -- ``RdmaEpConfig`` validation, ``Provider`` enum,
  ``provider_name()``, ``provider_from_string()``, iteration handling, and
  2-node validation
- ``test-rdma-vendors`` -- Vendor ID constants, ``RmaDescriptor``,
  ``AmoDescriptor`` struct layout
- ``test-rdma-endian`` -- Endian byte-swap helpers (host and optional device)
- ``test-rdma-common`` -- Provider key normalization, RD atomic depth,
  queue-pair init attributes, and backend config mapping
- ``test-bnxt-sizing`` -- BNXT DV queue sizing math:
  ``roundup_pow2``, ``align_up``, ``calc_wqe_sz``, ``compute_sq``,
  ``compute_rq``, ``cqe_size``
- ``test-dmabuf-verdict`` -- dma-buf capability discovery: the kernel config
  scan, errno classification, and the verdict latch that a first registration
  attempt decides
- ``test-ibv-wrapper-dmabuf`` -- ``IBVWrapper::reg_mr()`` with the verbs
  functions and the GPU runtime faked: the dma-buf attempt, the fall-back to
  plain registration, the file descriptor of a failed attempt, and the
  verdict each outcome leaves
- ``test-rdma-psn`` -- the initial PSN of a queue pair, with ``modify_qp``
  faked: ``ROCXIO_LOCAL_PSN`` is the send PSN and is advertised, the peer's
  PSN is the one expected, a loopback queue pair expects what it sends, and
  the value is 24 bits
- ``test-rdma-topology`` -- PCIe address parsing:
  ``ExtractBusNumber``, ``GetBusIdDistance``, ``GetLcaDepth``
- ``test-extract-endpoint`` -- CLI argument parser:
  ``extractEndpointName()``
- ``test-xio-timing`` -- host-side ``XioTimingStats`` aggregation
- ``test-tcp-exchange-layout`` -- two-node RDMA TCP exchange wire
  layout and socket byte helpers
- ``test-nvme-config`` -- NVMe command/status constants and config defaults
- ``test-nvme-helpers`` -- NVMe SQE/CQE helpers, PRP edge cases, and data
  pattern verification
- ``test-ep-config`` -- test-ep configuration defaults and SQE/CQE layout
- ``test-ep-launch-cpu-threads`` -- CPU-only round trip that drives
  ``xio::test_ep::launchCpuThreads()`` directly in polling, multi-
  thread, doorbell, and fixed-delay modes
- ``test-sdma-config`` -- SDMA endpoint config validation, host-visible type
  defaults, and validation rules
- ``test-sdma-packet-layout`` -- SDMA packet sizes, offsets, and
  opcode constants
- ``test-sdma-oss7-fused-copy`` -- the OSS7 fused copy: what the builder fills
  in, the stream form of its four lengths and the round trip, and the ring
  walker on a packet that wraps the ring and on one that is cut off
- ``test-sdma-peer-engine`` -- SDMA engine selection for a KFD peer link: the
  recommendation mask, an existing mapping, and the PCIe fallback
- ``test-sdma-queue-type`` -- the KFD queue type for each scheduling policy,
  with the node query faked
- ``test-script-*`` -- ``bash -n`` syntax checks for build, test,
  udev, and DKMS helper scripts
- ``test-coverage-summary`` -- the self-test of
  ``scripts/test/coverage-summary.py``: lcov files it makes up, merged and
  counted
- ``test-fetch-nvme-headers`` -- the NVMe header fetch, with a synthetic kernel
  tree and a stub ``curl``: headers copied from a tree, a download, and that a
  failed fetch leaves no file behind

System tests
------------

- ``test-ep-emulate`` -- Single-thread SQE/CQE round trip in
  emulation mode
- ``test-ep-emulate-multithread`` -- 4-thread, 16-iteration round
  trip; exercises per-thread queue indexing in the emulation kernel
- ``test-ep-emulate-timing`` -- Asserts that ``startTimes`` /
  ``endTimes`` and the aggregate ``XioTimingStats`` are populated
- ``test-ep-emulate-delay`` -- Asserts that a fixed CPU response
  delay is honoured
- ``test-sdma-oss7-reservation`` -- only in a build with the OSS7 SDMA packets:
  a GPU kernel reserves exactly the bytes of the copy it puts on a ring, with
  and without a signal
- ``test-rdma-completion-errors`` -- a GPU kernel waits on an Ionic or BNXT
  completion queue that the test writes itself, with no NIC: a completion in
  error is counted on the ``QueuePair`` with its status, the wait returns, and
  a failed ``QueuePair`` is not waited on again
- ``test-sdma-host-channels`` -- needs two GPUs with peer access: the count of
  host-initiated channels of a GPU pair as it grows, and a copy on one channel
  completing while another channel waits on a flag

Hardware tests
--------------

These require a GPU and the corresponding RDMA NIC. When hardware
is absent, tests report ``Skipped`` rather than ``Failed`` (see
below).

- ``test-rdma-loopback`` -- GPU-initiated RDMA WRITE loopback with
  LFSR verification (BNXT, MLX5, or Ionic)
- ``test-rdma-loopback-seed1`` through
  ``test-rdma-loopback-seed5`` -- Parameterized seed sweep (label:
  ``sweep``)
- ``test-rdma-2node`` -- Two-node RDMA test (BNXT, MLX5, Ionic, or
  ERNIC)
- ``test-rdma-ernic-loopback`` -- ERNIC loopback

Hardware skip detection
=======================

Hardware tests use a three-layer gating strategy:

1. **Compile-time gating** -- Tests are only registered with CTest
   when the corresponding ``GDA_BNXT``, ``GDA_MLX5``,
   ``GDA_IONIC``, or ``GDA_ERNIC`` CMake variable is enabled at
   configure time.

2. **Runtime detection** -- Each hardware test probes for the
   required NIC and GPU at startup. If the hardware is absent, the test
   prints ``SKIP: ...`` and exits with code 77. CTest recognises
   this via ``SKIP_RETURN_CODE 77`` and
   ``SKIP_REGULAR_EXPRESSION "SKIP:"`` properties set by
   ``xio_add_test()``.

3. **GPU resource allocation** -- Tests with the ``GPU`` flag
   declare ``RESOURCE_GROUPS "gpus:1"`` so CTest can schedule
   parallel tests without oversubscribing GPUs. The resource
   specification is auto-generated at configure time by
   ``cmake/XIODetectGPUs.cmake`` using ``rocm_agent_enumerator``.

CTest fixtures
--------------

Hardware tests depend on a ``RDMA_HW`` fixture that runs
``scripts/test/setup-rdma-loopback.sh`` via ``sudo`` before any
hardware test executes.  This fixture handles:

- Kernel module reload (``modprobe bnxt_re`` / ``ionic_rdma``)
- Ionic sysfs loopback mode configuration
- RDMA device renaming (udev fallback)
- IP address and static ARP neighbor setup
- GID table readiness polling

When you run ``ctest -L hardware``, CTest automatically runs the fixture
first in dependency order.

GPU resource spec
=================

At configure time, ``cmake/XIODetectGPUs.cmake`` runs ``rocm_agent_enumerator``
and writes ``build/ctest-resources.json`` with the detected GPU count.  When
``rocm_agent_enumerator`` is unavailable the module defaults to a
single GPU. Use the generated file for parallel GPU-aware test
scheduling:

.. code-block:: bash

   ctest --test-dir build \
     --resource-spec-file build/ctest-resources.json \
     --parallel 4

Environment
===========

Hardware tests automatically set ``LD_LIBRARY_PATH`` to include the
rdma-core build tree via the CTest ``ENVIRONMENT`` property.  No
manual ``export`` is needed when running through ``ctest``.

Shell script runner
===================

The convenience script ``scripts/test/test-rdma-ep-xio-loopback.sh``
wraps the compiled ``test-rdma-loopback`` binary with additional
features:

- Provider selection (``PROVIDER=bnxt|mlx5|ionic|auto``)
- Transfer size configuration (``TRANSFER_SIZE=256``)
- LFSR data-pattern seed (``LFSR_SEED=1``)
- Iteration count (``ITERATIONS=1``)
- RDMA device override (``ROCXIO_RDMA_DEVICE``)
- Auto-detection of build directory, test binary (``TEST_BIN``),
  and rdma-core library (``RDMA_CORE_LIB``)

.. code-block:: bash

   # Loopback with BNXT provider, 128 iterations
   PROVIDER=bnxt ITERATIONS=128 \
     scripts/test/test-rdma-ep-xio-loopback.sh

   # Ionic provider, 4 KiB transfers
   PROVIDER=ionic TRANSFER_SIZE=4096 \
     scripts/test/test-rdma-ep-xio-loopback.sh

   # Quick CTest-only run
   ctest --preset sweep

``xio-tester rdma-ep``
======================

``xio-tester rdma-ep`` runs GPU-initiated RDMA WRITEs with per-iteration
timing statistics and histogram support. It honours ``--memory-mode``
for queue and data buffer placement (see :ref:`memory-modes`).

.. code-block:: bash

   LIB=build/_deps/rdma-core/install/lib:/opt/rocm/lib

   # BNXT loopback (128 iterations, 4 KiB)
   sudo LD_LIBRARY_PATH="${LIB}" \
     HSA_FORCE_FINE_GRAIN_PCIE=1 \
     ./build/xio-tester rdma-ep \
     --provider bnxt \
     --device rocm-rdma-bnxt0 \
     --loopback --iterations 128 \
     --transfer-size 4096

   # Ionic loopback
   sudo LD_LIBRARY_PATH="${LIB}" \
     HSA_FORCE_FINE_GRAIN_PCIE=1 \
     ./build/xio-tester rdma-ep \
     --provider ionic \
     --device rocm-rdma-ionic0 \
     --loopback --iterations 128 \
     --transfer-size 4096

   # With data buffer in VRAM (memory-mode bit 3)
   sudo LD_LIBRARY_PATH="${LIB}" \
     HSA_FORCE_FINE_GRAIN_PCIE=1 \
     ./build/xio-tester rdma-ep \
     --provider bnxt \
     --device rocm-rdma-bnxt0 \
     --loopback --iterations 128 \
     --transfer-size 4096 \
     --memory-mode 8

The ``--device`` flag selects the RDMA device by name (as shown by
``rdma link show``). When omitted, topology-based selection picks
the NIC closest to the GPU.

Infinite mode and SIGINT
------------------------

Pass ``--iterations 0`` to run indefinitely. Press **Ctrl-C** to stop
gracefully; the GPU kernel polls a host-mapped ``stopRequested``
flag after each RDMA WRITE completion and exits cleanly.

.. code-block:: bash

   # Infinite loopback with --less-timing stats
   sudo LD_LIBRARY_PATH="${LIB}" \
     HSA_FORCE_FINE_GRAIN_PCIE=1 \
     ./build/xio-tester rdma-ep \
     --provider bnxt \
     --device rocm-rdma-bnxt0 \
     --loopback --iterations 0 \
     --less-timing

SIGINT handling is supported by all endpoints: ``nvme-ep``, ``rdma-ep``,
``test-ep``, and ``sdma-ep``.

Per-iteration data verification
-------------------------------

``--verify`` checks the LFSR data pattern after *each* RDMA WRITE
completion, not just at the end. Verification runs outside the
timing window so it doesn't inflate latency measurements. On
mismatch the kernel prints the iteration number and byte offset.

.. code-block:: bash

   sudo LD_LIBRARY_PATH="${LIB}" \
     HSA_FORCE_FINE_GRAIN_PCIE=1 \
     ./build/xio-tester rdma-ep \
     --provider bnxt \
     --device rocm-rdma-bnxt0 \
     --loopback --iterations 128 \
     --transfer-size 256 --verify

GPU configuration for multi-wavefront kernels
=============================================

Any endpoint kernel that spans multiple wavefronts (i.e., the thread
block contains more threads than the hardware wavefront size) uses
``__syncthreads()`` barriers to coordinate work across wavefronts.
These barriers prevent the GPU scheduler from preempting the workgroup
mid-execution. Two amdgpu driver behaviours interact badly with
non-preemptible workgroups and must be configured before running long
or infinite multi-wavefront kernels.

For ``nvme-ep`` this applies when ``--batch-size`` exceeds the
wavefront size (typically 32 on RDNA or 64 on CDNA). Other
endpoints are similarly affected whenever their GPU kernels launch
thread blocks larger than one wavefront.

Background on GPU preemption and reset is documented in the
`amdgpu module parameters`_ section of the Linux kernel
documentation. The ``cwsr_enable`` parameter (Compute Wave Store
and Resume) controls mid-wave preemption support. When a workgroup
holds a ``__syncthreads()`` barrier, CWSR can't save and restore
individual waves, so the entire workgroup becomes non-preemptible.
See also the `ROCm system debugging guide`_ for related environment
variables.

.. _amdgpu module parameters:
   https://www.kernel.org/doc/html/next/gpu/amdgpu/module-parameters.html
.. _ROCm system debugging guide:
   https://rocm.docs.amd.com/en/latest/how-to/system-debugging.html

Disable GPU power management
----------------------------

On headless systems the amdgpu driver periodically suspends and resumes
the GPU (every ~20 seconds) via two independent mechanisms: DPM (Dynamic
Power Management) level switching and PCI runtime power management
(``runpm``). Both are described in the `amdgpu module parameters`_
documentation.

Single-wavefront kernels survive these suspend/resume cycles because
CWSR can preempt and restore them. Multi-wavefront kernels
that hold ``__syncthreads()`` barriers can't be preempted, so a
power-gate cycle terminates the kernel and resets the GPU. A GPU
reset can cause system-wide instability including crashes in
unrelated processes.

Both DPM and PCI runtime PM must be disabled. Set them at runtime
before launching kernels:

.. code-block:: bash

   # Set DPM to high performance
   echo high | sudo tee \
     /sys/class/drm/card1/device/\
   power_dpm_force_performance_level

   # Disable PCI runtime power management
   echo on | sudo tee \
     /sys/class/drm/card1/device/power/control

To make ``runpm`` persist across reboots, add it to the modprobe configuration
alongside ``lockup_timeout``:

.. code-block:: bash

   echo "options amdgpu lockup_timeout=-1 runpm=0" \
     | sudo tee /etc/modprobe.d/amdgpu-lockup.conf
   sudo update-initramfs -u

The ``power_dpm_force_performance_level`` can't be persisted via
modprobe and must be set each session, for example via a systemd
unit or ``rc.local`` script.

To restore automatic power management afterwards:

.. code-block:: bash

   echo auto | sudo tee \
     /sys/class/drm/card1/device/\
   power_dpm_force_performance_level
   echo auto | sudo tee \
     /sys/class/drm/card1/device/power/control

.. note::

   The ``card1`` path assumes the GPU is the second DRM device.
   Check ``ls /sys/class/drm/`` to find the correct card number
   for your system.

Set compute lockup timeout to infinity
--------------------------------------

The amdgpu driver's ``lockup_timeout`` parameter (default 2000 ms)
resets the GPU if a compute dispatch does not signal its completion
fence within the timeout window. Infinite-mode kernels never
complete by design, and long-running finite kernels may also exceed
the default. The `amdgpu module parameters`_ documentation
describes the timeout format and default values.

This parameter is read-only at runtime and must be set at module
load time. Create a modprobe configuration file and rebuild the
initramfs so the setting takes effect when the amdgpu module loads
during boot:

.. code-block:: bash

   echo "options amdgpu lockup_timeout=-1" \
     | sudo tee /etc/modprobe.d/amdgpu-lockup.conf
   sudo update-initramfs -u
   sudo reboot

Verify after reboot:

.. code-block:: bash

   cat /sys/module/amdgpu/parameters/lockup_timeout
   # Should show: -1

Both settings are required for any endpoint kernel that uses
multi-wavefront thread blocks in infinite or long-running mode.
Single-wavefront kernels and short-duration tests don't need them.

Add new tests
=============

Use the ``xio_add_test()`` CMake function defined in
``cmake/XIOTestHelpers.cmake``:

.. code-block:: cmake

   xio_add_test(
     NAME test-my-feature
     SOURCE test-my-feature.hip
     LABELS unit rdma
     TIMEOUT 30
     INCLUDE_DIRS ${CMAKE_SOURCE_DIR}/src/my-dir
   )

Parameters:

- ``NAME`` -- Test target and CTest name (required)
- ``SOURCE`` -- HIP source file (required)
- ``LABELS`` -- CTest labels for filtering
- ``TIMEOUT`` -- Seconds (defaults by label: unit=60,
  hardware=300, stress=600, other=120)
- ``INCLUDE_DIRS`` -- Extra include directories
- ``EXTRA_ARGS`` -- Arguments passed to the test binary
- ``GPU`` -- If set, adds resource groups, skip detection, and
  ``LD_LIBRARY_PATH``

For hardware tests that need the RDMA fixture, add after registration:

.. code-block:: cmake

   set_tests_properties(test-my-feature PROPERTIES
     FIXTURES_REQUIRED RDMA_HW)

CI integration
==============

The GitHub Actions workflows run tests as follows:

- **build-check**: ``ctest -L "unit"`` -- CPU-only tests in a
  ``rocm/dev-ubuntu-24.04:7.2`` container (no GPU)

Hardware and sweep tests are not run in CI -- they require physical
NIC and GPU hardware.

Code coverage
=============

``README.md`` has two coverage badges, both of the library, ``src/``, and both
made on ``main`` by ``.github/workflows/coverage.yml``, which writes them to the
branch ``badges``. They are two measures of what three sets of tests run:

- The tests that need no hardware.
- The VM tests (``.github/workflows/test-vm.yml``), whose guest has an emulated
  GPU, NVMe drives and an RDMA NIC, and which therefore run the endpoints
  against devices. Each lane measures what it runs.
- The micro tests (``tests/micro``).

**Host Code Cov.** is of host code: of the lines that have code in an object
of a build with ``-DXIO_USE_CODE_COVERAGE=ON``, those a test ran. An object no
test ran counts in full as not run.

**GPU Code Cov.** is of device code: of the lines that the kernels of the
measured programs have in their line tables, those that ran on the emulated
GPU. The programs are ``xio-tester`` and the tests of each VM lane, and the
micro tests. The badge gives the number of lines beside the percentage,
because a ``__device__`` function that none of those kernels uses has no code,
and is absent rather than uncovered.

Both leave out the code for devices that none of those tests has, which
``scripts/test/coverage-exclude.txt`` lists with the reasons: the Broadcom BNXT
and Mellanox mlx5 RDMA providers. That code is tested on the hardware itself,
and counting it would put a ceiling on the figures that no test in CI could
lift.

How host code is measured
-------------------------

``-DXIO_USE_CODE_COVERAGE=ON`` compiles host code with ``--coverage``: every
object gets a ``.gcno`` file beside it, which lists the lines that have code,
and every program that runs adds its counts to a ``.gcda`` file there.
``scripts/test/coverage-gcov.py`` reads them through ``llvm-cov gcov`` and
writes lcov. Two things use it:

- ``scripts/test/coverage-unit.sh`` builds such a tree, runs the tests that
  need no hardware and writes ``build-coverage/coverage/unit.lcov`` and
  ``unit.txt``.
- A VM lane's guest script, with ``XIO_COVERAGE=1``, builds that way and
  writes ``build/coverage/host.lcov`` when it ends, which the workflow takes
  out of the guest.

This is the gcov kind of coverage and not the source-based kind of clang
(``-fprofile-instr-generate``), because the clang of ROCm 10.2, which the VM
guest has, cannot build the latter for a HIP source that is compiled with
``-fgpu-rdc`` and has a static initializer: it stops with "unknown special
variable with appending linkage: llvm.global_ctors".

The micro tests build without ``-fgpu-rdc`` and measure their host code the
source-based way, which counts more of a function's lines as lines. Their
coverage therefore only adds to the lines the other two have: a line of
theirs counts where the gcov files have that line, as one that ran.

How device code is measured
---------------------------

A build for coverage gives device code a line table, which changes no
instruction. The rocjitsu that serves a GPU has a plugin that records which
instructions of each kernel ran, and ``tests/micro/rocjitsu/gpu-line-cov.py``
looks those up in the line tables. ``tests/micro/README.md`` and
``tests/micro/rocjitsu/README.md`` describe the plugin and the image that has
it.

In a VM lane there is a step between the two. The guest's ROCr translates a
code object as it loads it, from gfx1250 revision B0, which the compiler
writes, to A0, which the emulated GPU is (``libhsa_hotswap_rocjitsu.so``). The
instructions that ran are then not at the addresses the line table has.
``rj_pretranslate`` of the rocjitsu image makes the same translation outside
the guest, and ``gpu-line-cov.py --loaded`` takes an address of the translated
code back to one of the code the compiler wrote, by aligning the two versions
of each function.

The figures
-----------

``scripts/test/coverage-summary.py`` merges the lcov files into both figures,
with a table by directory:

.. code-block:: bash

   scripts/test/coverage-unit.sh
   scripts/test/coverage-summary.py \
     --host build-coverage/coverage/unit.lcov \
     --host-hits build-micro/results/coverage/host.lcov \
     --gpu build-micro/results/coverage/gpu.lcov

Each VM lane keeps what it measured as the artifact ``coverage-vm-<lane>``:
``host.lcov`` for ``--host`` and ``gpu.lcov`` for ``--gpu``. On 2026-12-18,
with five of the six lanes run in one guest on a workstation, the three sets
of tests together ran 50% of 10782 host lines and 36% of 1105 device lines.
The tests that need no hardware and the micro tests alone run 22% of the host
lines.

Two figures have a floor, under which a pull request fails. A floor is set a
little under what is measured so that the figure cannot slide; raise it as
tests are added:

==================================  =====  =========  ===================
Figure                              Floor  Measured   Checked by
==================================  =====  =========  ===================
Host lines, tests without hardware  16%    17.2%      ``coverage.yml``
Device lines of the micro tests     85%    92.3%      ``test-micro.yml``
==================================  =====  =========  ===================

The measured figures are of 2026-12-18. About 720 more host lines that no test
runs, or seven more device lines among those the micro tests' kernels have,
would bring a figure under its floor: the answer is a test for them, with the
hardware faked where it has to be, as ``test-rdma-psn`` and
``test-ibv-wrapper-dmabuf`` do. The VM lanes have no floor: each shows what it
ran in its job summary.

``coverage-unit.sh`` needs clang for the C++ sources as well as the HIP ones,
which it sets, and an ``llvm-cov`` that reads what that clang wrote. ROCm 10.2
ships one. ROCm 7.2 does not, and Ubuntu's ``llvm-20`` reads its files;
``coverage-gcov.py`` takes the first it finds that does.

CI runs it in the ``rocm/dev-ubuntu-24.04:7.2`` container. To do the same
there, where the files it leaves, ``build-coverage`` among them, are root's:

.. code-block:: bash

   docker run --rm --user root -v "$PWD:/w" -w /w \
     rocm/dev-ubuntu-24.04:7.2 bash -c '
       apt-get update &&
       apt-get install -y cmake curl libcli11-dev libdrm-dev \
         libopenmpi-dev openmpi-bin llvm-20 &&
       scripts/test/coverage-unit.sh -DOFFLOAD_ARCH=gfx942:xnack+'

Sanitizers
==========

Two CMake options build the host code for a sanitizer, with every report fatal,
so that a test which trips one fails. Device code is not instrumented:

- ``-DXIO_USE_SANITIZERS=ON`` -- AddressSanitizer, LeakSanitizer and
  UndefinedBehaviorSanitizer
- ``-DXIO_USE_THREAD_SANITIZER=ON`` -- ThreadSanitizer, which cannot be
  combined with the others

``ctest-no-hardware.yml`` runs the tests that need no hardware under each, in
the ``rocm/dev-ubuntu-24.04:7.2`` container. To do the same on a workstation,
with the clang of ROCm for every language so that one sanitizer runtime is
linked:

.. code-block:: bash

   cmake -S . -B build-asan -DBUILD_TESTING=ON \
     -DCMAKE_C_COMPILER=/opt/rocm/llvm/bin/clang \
     -DCMAKE_CXX_COMPILER=/opt/rocm/llvm/bin/clang++ \
     -DXIO_USE_SANITIZERS=ON
   cmake --build build-asan -j "$(nproc)"
   TSAN_OPTIONS="suppressions=$PWD/tests/sanitizers/tsan.supp" \
     ctest --test-dir build-asan \
       --label-exclude 'hardware|system|integration' \
       --resource-spec-file "$PWD/build-asan/ctest-resources.json"

Four things to know:

- The ``integration`` tests are left out. They build the examples against an
  installed library, and an example does not link the sanitizer runtime.
- ``tests/sanitizers/tsan.supp`` lists the data races ThreadSanitizer is run
  past, and why. Today that is test-ep in emulation mode, whose kernel and
  responder are two host threads sharing queues with no atomics and no lock.
- ThreadSanitizer keeps its bookkeeping at fixed addresses, which the 32 bits
  of mmap randomization Ubuntu 24.04 ships with (``vm.mmap_rnd_bits``) can put
  the program in the way of. It then starts the program again with
  randomization off. In a container that fails with "unable to disable ASLR",
  because the default seccomp profile of Docker refuses the ``personality()``
  call; run the container with ``--security-opt seccomp=unconfined``, or set
  ``vm.mmap_rnd_bits`` to 28 on its host. GitHub's runners have 28, so the CI
  leg needs neither.
- CI has no GPU. On a machine that has one, some of the tests that use it
  fail under the sanitizers for reasons inside the ROCm runtime: it leaks at
  exit, it has a data race of its own, and its AddressSanitizer runtime
  crashes when the HIP runtime allocates device memory. Seen with ROCm 10.2.

``-DXIO_STRICT_WARNINGS=ON`` compiles with the warning sets of
``cmake/XIOClangCompilerOptions.cmake`` and
``cmake/XIOGNUCompilerOptions.cmake``. It is off by default because the tree
does not meet them yet: ``cmake/XIOCompilerOptions.cmake`` has the count.

Micro tests on an emulated GPU
==============================

``tests/micro`` holds 971 small GPU tests of the primitives the endpoints are
built from: the queue and doorbell helpers of ``xio.h``, the data pattern, a GPU
kernel driving NVMe queues, two GPUs at once, and SDMA queues. They need no GPU,
NIC or drive: the host needs Docker, Python 3 and ``/dev/kvm``.

The same binaries, compiled for the emulated GPU, run in two tiers. The
``local`` tier runs them under the GPU emulator with no virtual machine and with
its race detector on. The ``vm`` tier boots a kernel and an initramfs directly
in a small virtual machine that has two emulated GPUs, two doorbell test devices
and an emulated NVMe controller.

They are CTest tests with the label ``micro``, registered when
``XIO_BUILD_MICRO_TESTS`` is on. They are compiled for the emulated GPU in a
container, not by the build, so ``tests/micro`` also configures on its own, on a
host that has no ROCm:

.. code-block:: bash

   tests/micro/import-guest-image.sh -t xio-micro-guest:local
   cmake -S tests/micro -B build-micro/ctest \
     -DXIO_MICRO_GUEST_IMAGE=xio-micro-guest:local \
     -DXIO_MICRO_COVERAGE=ON
   ctest --test-dir build-micro/ctest -L micro -j 8 --output-on-failure

The first command is needed once. ``micro-setup`` builds the tests, each
``micro-local-*`` test runs one set of cases in the ``local`` tier, each
``micro-vm-*`` test runs the cases of one binary in a virtual machine of its
own, and ``micro-report`` writes the results of all of them and a coverage
report to ``build-micro/results``. ``-L micro-local`` and ``-L micro-vm`` select
a tier.

``tests/micro/README.md`` describes the tiers, the sets, the test matrix, how to
write a case, the coverage report and the known issues.

VM-isolated testing
===================

Hardware and RDMA tests can trigger kernel panics on bare metal.
For a safer alternative that isolates failures inside a QEMU VM,
see :doc:`vm-testing`.

.. _CTest:
   https://cmake.org/cmake/help/latest/manual/ctest.1.html
