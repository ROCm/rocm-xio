.. meta::
  :description: Learn about the environment variables used in ROCm XIO
  :keywords: ROCm, documentation, environment, variables, XIO

******************************
ROCm XIO environment variables
******************************

ROCm XIO reads several environment variables at runtime to
control library behaviour. All ROCm XIO variables use the
``ROCXIO_`` prefix, following ROCm ecosystem conventions.

Logging
-------

``ROCXIO_LOG_LEVEL``
  Controls the verbosity of library diagnostic output.
  Integer value from 0 to 5. The default is **2** (warn).

  ======  ==========  ====================================
  Value   Level       Description
  ======  ==========  ====================================
  0       None        Suppress all library output
  1       Error       Fatal errors only
  2       Warn        Errors and warnings (default)
  3       Info        Informational messages
  4       Debug       Detailed debug diagnostics
  5       Trace       Maximum verbosity
  ======  ==========  ====================================

  Example:

  .. code-block:: bash

     ROCXIO_LOG_LEVEL=3 sudo ./build/xio-tester nvme-ep \
       --controller /dev/nvme0 --read-io 10

``ROCXIO_VERBOSE``
  Boolean. Accepts ``"1"`` or ``"true"`` (case-insensitive)
  to enable verbose output from the library. The xio-tester
  ``-v`` flag also sets this internally.

  .. code-block:: bash

     ROCXIO_VERBOSE=1 sudo ./build/xio-tester test-ep

Device configuration
--------------------

``ROCXIO_NVME_DEVICE``
  Default NVMe controller device path (for example,
  ``/dev/nvme0``). Used by unit tests when no
  ``--controller`` argument is supplied. Falls back to the
  legacy ``NVME_DEVICE`` environment variable for backward
  compatibility.

  .. code-block:: bash

     ROCXIO_NVME_DEVICE=/dev/nvme2 ctest -R nvme

RDMA queue pairs
----------------

``ROCXIO_LOCAL_PSN``
  The initial packet sequence number (PSN) that the RDMA endpoint's queue
  pair sends from. Decimal integer; the default is **0**, which keeps the
  behaviour of earlier releases. Values are taken modulo 2\ :sup:`24`, the
  size of the PSN space, and a value that is not a number is ignored.

  The value is programmed as the send PSN of the queue pair, advertised to the
  peer in the local connection information, and used to seed the providers'
  own send-PSN tracking. What the peer advertises is the PSN this side
  expects to receive from, so the two sides may use different values. Set it
  when connecting to a peer that expects a PSN other than 0.

  In a two-node run, set it on each node before starting; the value reaches
  the peer through the TCP connection information exchange, which carries it
  since this variable was added. Both nodes must run the same build, as the
  size of that message changed.

  .. code-block:: bash

     ROCXIO_LOCAL_PSN=111111 sudo ./build/xio-tester rdma-ep \
       --provider mlx5 --device mlx5_0 --loopback

Interaction with ROCm variables
-------------------------------

ROCm XIO also respects standard ROCm environment variables:

``HSA_FORCE_FINE_GRAIN_PCIE``
  Must be set to ``1`` for PCIe peer-to-peer DMA operations
  with fine-grained device memory.

``ROCM_PATH``
  ROCm installation prefix. Defaults to ``/opt/rocm`` when
  not set.

``HIP_VISIBLE_DEVICES``
  Restrict visible GPU devices for the HIP runtime.
