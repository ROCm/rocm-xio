.. meta::
  :description: Learn how to build and install ROCm XIO
  :keywords: ROCm, documentation, XIO, CMake, HSA, runtime libraries

**************************
Build and install ROCm XIO
**************************

.. Describe installation path, success output, and optional configurations.

Build ROCm XIO
==============

Prerequisites
-------------

.. moved these prerequisites towards the top of the page

- CMake 3.21 or later
- ROCm 7.2 or later
- HSA runtime libraries
- ``libdrm`` and ``libdrm_amdgpu`` development packages

You need these library dependencies:

.. code-block:: bash

   sudo apt install rocm-hip-sdk rocminfo cmake \
   libdrm-dev libhsa-runtime-dev

The ``xio-tester`` CLI tool (built by default via
``BUILD_CLIENTS=ON``) additionally requires CLI11:

.. code-block:: bash

   sudo apt install libcli11-dev

To build the library without the tester (and without the CLI11
dependency), pass ``-DBUILD_CLIENTS=OFF``.

Quick start
-----------

.. code-block:: bash

   mkdir -p build
   cmake -S . -B build
   cmake --build build --target all

Output locations:

- Library: ``build/librocm-xio.a``
- Tester: ``build/xio-tester``
- Compliance checker: ``scripts/rocm-xio-check``

Compliance checker
------------------

Run the compliance checker to verify that a target system has the core ROCm
runtime pieces that ROCm XIO expects, along with endpoint-specific readiness
signals for ``test-ep``, ``nvme-ep``, ``rdma-ep``, and ``sdma-ep``:

.. code-block:: bash

   ./scripts/rocm-xio-check

Use ``--strict`` to make any warning fail the process, or ``--root`` to
inspect an alternate filesystem root such as a mounted image:

.. code-block:: bash

   ./scripts/rocm-xio-check --strict
   ./scripts/rocm-xio-check --root /mnt/target-root

CMake configuration options
----------------------------

.. code-block:: bash

   # Specify GPU architecture (auto-detected if not specified)
   cmake -S . -B build -DOFFLOAD_ARCH=gfx942:xnack+

   # Specify ROCm installation path (default: /opt/rocm)
   cmake -S . -B build -DROCM_PATH=/opt/rocm-7.1.0

   # Build library only (no tester, no CLI11 dependency)
   cmake -S . -B build -DBUILD_CLIENTS=OFF

   # Build documentation only (Sphinx + Breathe + Doxygen, no HIP required)
   cmake -S . -B build-docs -DXIO_DOCS_ONLY=ON -DXIO_BUILD_DOCS=ON
   cmake --build build-docs --target sphinx-html

   # Build documentation as part of a normal ROCm XIO build
   cmake -S . -B build -DXIO_BUILD_DOCS=ON

   # Take the Linux NVMe headers from a kernel tree, not from the network
   cmake -S . -B build \
     -DXIO_KERNEL_HEADERS_DIR=/lib/modules/$(uname -r)/build

Build without network access
----------------------------

The NVMe endpoint's definitions are generated from two Linux headers,
``include/linux/nvme.h`` and ``include/uapi/linux/nvme_ioctl.h``. The first
build downloads them from the Linux repository at a pinned tag, so that every
build generates the same definitions, and keeps them in
``src/include/external/nvme``. Later builds reuse them.

Where the build has no route to GitHub, or reaches it through a proxy that the
download does not get past, set ``XIO_KERNEL_HEADERS_DIR`` to a kernel tree on
the build machine. The headers are then copied from it and nothing is
downloaded. The tree is a kernel source tree or an installed headers tree, such
as ``/lib/modules/$(uname -r)/build`` once the distribution's kernel headers
package is installed. The definitions generated from the headers of Linux 6.1
to 6.18 are identical, so a tree of any of those versions builds the same
endpoint as the download does.

To fetch the headers again, or to change where they come from, delete
``src/include/external/nvme`` and build.

CMake build targets
-------------------

Primary targets
~~~~~~~~~~~~~~~

.. code-block:: bash

   cmake --build build --target rocm-xio   # Library only
   cmake --build build --target xio-tester  # Tester only
   cmake --build build --target all         # Both (default)

Code generation targets
~~~~~~~~~~~~~~~~~~~~~~~

.. code-block:: bash

   cmake --build build --target endpoint-registry-generated
   cmake --build build --target nvme-ep-generated
   cmake --build build --target rdma-vendor-headers-generated
   cmake --build build --target fetch-nvme-headers
   cmake --build build --target fetch-rdma-headers
   cmake --build build --target fetch-external-headers

Testing targets
~~~~~~~~~~~~~~~

.. code-block:: bash

   ctest --preset unit          # CPU-only tests (CI)
   ctest --preset system        # GPU emulation tests
   ctest --preset hardware      # NIC + GPU tests
   ctest --preset sweep         # Multi-seed loopback
   ctest --preset integration   # Install + example tests
   ctest --preset all           # Everything

See :ref:`testing` for details on labels, hardware skip
detection, and fixtures.

Utility targets
~~~~~~~~~~~~~~~

.. code-block:: bash

   cmake --build build --target list           # Supported GPUs
   cmake --build build --target asm            # Dump assembly
   cmake --build build --target lint-format    # Check formatting
   cmake --build build --target format         # Fix formatting
   cmake --build build --target lint-spell     # Spell-check docs
   cmake --build build --target lint-codespell # codespell check
   cmake --build build --target lint-all       # All linting
   cmake --build build --target doxygen        # Doxygen XML only
   cmake --build build --target sphinx-html    # Full HTML (runs Doxygen too)
   cmake --build build --target docs-venv      # Create docs venv
   cmake --build build --target docs-serve     # Live-reload server
   cmake --build build --target clean-all      # Remove artifacts
   cmake --build build --target clean-external # Remove headers

Build output structure
----------------------

::

   build/
   ├── xio-tester              # Test application
   ├── librocm-xio.a           # Static library
   ├── docs/                   # (if XIO_BUILD_DOCS=ON)
   │   └── html/               # Sphinx HTML output
   ├── docs-doxygen/           # Doxygen cwd + ``xml/`` (intermediate)
   └── CMakeFiles/

Build system details
--------------------

- **HIP compilation**: Uses ``hipcc`` with ``-fgpu-rdc`` for
  relocatable device code
- **Device code extraction**: Tester links with ``hipcc`` to
  extract device code from the static library
- **Code generation**: Automatic generation of the endpoint
  registry and external headers
- **GPU architecture detection**: Auto-detects via ``rocminfo``
  or can be specified via ``OFFLOAD_ARCH``


Install ROCm XIO
================

Default location (``/opt/rocm``)
--------------------------------

.. code-block:: bash

   cmake --install build

Custom location
---------------

.. code-block:: bash

   cmake --install build --prefix /tmp/rocm-xio-test

   export CMAKE_PREFIX_PATH=/tmp/rocm-xio-test:$CMAKE_PREFIX_PATH
   cd /tmp
   cat > test-find-package.cmake << 'EOF'
   cmake_minimum_required(VERSION 3.21)
   project(test)
   find_package(rocm-xio REQUIRED)
   message(STATUS "Found rocm-xio: ${rocm-xio_VERSION}")
   EOF
   cmake -P test-find-package.cmake

Install with tester
-------------------

.. code-block:: bash

   cmake -S . -B build -DINSTALL_TESTER=ON
   cmake --install build --prefix /tmp/rocm-xio-test

Install layout
~~~~~~~~~~~~~~

::

   <prefix>/                         # /opt/rocm by default
   ├── bin/
   │   └── rocm-xio-check
   │   └── xio-tester                # (INSTALL_TESTER=ON only)
   ├── include/rocm-xio/
   │   ├── xio.h
   │   ├── xio-endpoint-registry.h
   │   └── endpoints/
   │       ├── nvme-ep/
   │       │   └── nvme-ep.h
   │       ├── rdma-ep/
   │       │   └── rdma-ep.h
   │       ├── sdma-ep/
   │       │   ├── sdma_device.hpp
   │       │   ├── sdma-host-queue.h
   │       │   ├── sdma-tester.h
   │       │   ├── sdma-ep.h
   │       │   └── sdma_pkt_struct.h
   │       └── test-ep/
   │           └── test-ep.h
   └── lib/
       ├── librocm-xio.a
       └── cmake/rocm-xio/
           ├── rocm-xio-config.cmake
           ├── rocm-xio-config-version.cmake
           └── rocm-xio-targets.cmake
