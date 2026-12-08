.. meta::
  :description: Serve GPU-initiated NVMe I/O as a Linux block device with ublk
  :keywords: ROCm, documentation, XIO, ublk, NVMe, block device, GPU

.. _ublk:

****************************
Use the rocm-xio ublk server
****************************

``xio-ublk`` is a `ublk
<https://docs.kernel.org/block/ublk.html>`_ server that presents an NVMe
namespace as an ordinary Linux block device, ``/dev/xio-ublkN``, while the
I/O itself is issued by the GPU through :ref:`nvme-ep`.  Anything that
can use a block device (``fio``, ``dd``, a filesystem) can then drive
the GPU-to-NVMe path without linking against rocm-xio.

Each ublk queue is served by one thread that owns one NVMe I/O queue
and its doorbells.  The thread receives block requests from the ublk
driver over ``io_uring``, has them executed on its NVMe queue, and
commits the results.  Two engines can drive that queue:

* ``gpu`` -- a ``gpuKernelPersistent`` instance builds the commands,
  rings the doorbells, and polls for completions.  This is the same
  queue model as the :ref:`fio engine <fio-engine>`.
* ``cpu`` -- the queue thread does the same work itself from user
  space, writing to the queue memory and the mapped BAR0 doorbells
  without entering the kernel NVMe driver.

Both engines share their NVMe queue setup code with the fio engine, and
both leave the remaining NVMe queues to the kernel driver, so the
kernel block device, a ``cpu`` server, and a ``gpu`` server can use the
same drive at the same time.

.. note::

   ``xio-ublk`` is new.  It has been exercised on one drive and one
   kernel only, so treat the namespace it serves as scratch storage.

Prerequisites
=============

* Linux 6.4 or newer with ``ublk_drv`` (``sudo modprobe ublk_drv``)
* ``liburing`` development files (``apt install liburing-dev``)
* For the ``nvme`` backend: everything the fio engine needs, namely the
  rocm-xio kernel module (see :ref:`kernel-module`), a supported AMD
  GPU, and a non-mounted NVMe controller node

Build
=====

The server is optional and off by default:

.. code-block:: bash

   cmake -S . -B build -DXIO_BUILD_UBLK=ON
   cmake --build build --target xio-ublk -j "$(nproc)"

Options
=======

.. list-table::
   :header-rows: 1
   :widths: 28 14 58

   * - Option
     - Default
     - Description
   * - ``--backend``
     - ``nvme``
     - ``nvme`` for GPU-initiated NVMe I/O, or ``ram`` for a RAM disk
       that needs no GPU or NVMe hardware.
   * - ``--controller``
     - none
     - NVMe **controller** node such as ``/dev/nvme1``, not a namespace
       path.  Required by the ``nvme`` backend.  Namespace 1 is served.
   * - ``--dev-id``
     - auto
     - ublk device number ``N`` in ``/dev/ublkbN``.
   * - ``--name``
     - ``ublkN``
     - Alias for the block device.  The ublk driver always names the
       device ``/dev/ublkbN`` and has no way to register another name,
       so the server creates the symlink ``/dev/xio-NAME`` to it and
       removes it on shutdown.
   * - ``--queues``
     - ``1``
     - Number of ublk queues.  Each one takes a thread, an NVMe I/O
       queue, and a persistent GPU kernel.
   * - ``--depth``
     - ``32``
     - ublk queue depth.  Must be a power of two.
   * - ``--max-io-size``
     - ``128k``
     - Largest request the block layer may send, a multiple of 4096 up
       to 512K.  Sets the per-request buffer size.
   * - ``--engine``
     - ``gpu``
     - What drives the NVMe queue and doorbells: ``gpu`` or ``cpu``.
       The ``cpu`` engine needs ``--memory-mode 0`` and ``--depth``
       below ``--nvme-queue-size``.
   * - ``--gpu-id``
     - ``0``
     - HIP device index.  The ``cpu`` engine still uses the GPU runtime
       to allocate and map the queue and data buffers.
   * - ``--nvme-queue-id``
     - ``0``
     - NVMe queue ID for ublk queue 0; ublk queue ``k`` uses this value
       minus ``k``.  ``0`` selects the highest queue IDs the controller
       offers.
   * - ``--nvme-queue-size``
     - ``64``
     - NVMe submission and completion queue entries.
   * - ``--memory-mode``
     - ``0``
     - ``XIO_MEM_MODE_*`` flags for the NVMe queues.  The data buffer
       must stay in host memory, so bit 3
       (``XIO_MEM_MODE_DATA_DEVICE``) is rejected.
   * - ``--ram-size``
     - ``64m``
     - Capacity of the ``ram`` backend.

Run
===

.. warning::

   The ``nvme`` backend takes NVMe hardware queues away from the kernel
   driver.  Only target a non-mounted drive, and identify it by its
   stable ``/dev/disk/by-id/`` name before resolving the controller
   node.  Pointing ``--controller`` at the drive that holds a mounted
   filesystem **will corrupt it**.

Check the ublk frontend without any GPU or NVMe hardware:

.. code-block:: bash

   sudo modprobe ublk_drv
   sudo ./build/xio-ublk --backend ram --ram-size 256m --queues 2

Serve an NVMe namespace through the GPU.  The example uses the spare
MTR SLC drive at ``/dev/nvme1`` with ``--nvme-queue-id 32``, the
known-good value for that controller:

.. code-block:: bash

   sudo LD_LIBRARY_PATH=/opt/rocm/lib \
     HSA_FORCE_FINE_GRAIN_PCIE=1 \
     ./build/xio-ublk \
       --controller /dev/nvme1 \
       --nvme-queue-id 32 \
       --depth 32

The server prints the block device name once it is ready and then runs
in the foreground:

.. code-block:: text

   xio-ublk: /dev/xio-ublk0 -> /dev/ublkb0 ready (nvme/gpu backend, ...)

Drive it from another terminal with any block I/O tool:

.. code-block:: bash

   sudo fio --name=ublk --filename=/dev/xio-ublk0 --direct=1 \
     --rw=randread --bs=4k --iodepth=16 --ioengine=io_uring \
     --runtime=15 --time_based=1

To serve the same drive from user space on a second queue, start
another server with the ``cpu`` engine and a different NVMe queue ID:

.. code-block:: bash

   sudo LD_LIBRARY_PATH=/opt/rocm/lib \
     HSA_FORCE_FINE_GRAIN_PCIE=1 \
     ./build/xio-ublk \
       --controller /dev/nvme1 \
       --engine cpu \
       --nvme-queue-id 31 \
       --name cpu

Stop a server with ``Ctrl-C`` or ``SIGTERM``.  It waits for
outstanding requests, removes the block device and its alias, and
returns the NVMe queues to the kernel driver.

Limitations
===========

* Only read and write are implemented.  The device does not advertise
  discard, write-zeroes, or a volatile write cache, so the block layer
  never sends a flush.  Data written to a drive that has a volatile
  write cache is therefore not guaranteed durable across power loss.
* The persistent GPU kernel does not report the NVMe completion status,
  so with the ``gpu`` engine a failed NVMe command is reported to the
  block layer as success.  The ``cpu`` engine reports failures as I/O
  errors.
* The ublk driver copies each request between its pages and the
  server's host data buffer.  GPU VRAM data buffers and ublk zero-copy
  are not supported.
* With the ``gpu`` engine each queue's persistent kernel executes one
  NVMe command at a time, so throughput scales with ``--queues`` rather
  than ``--depth``.  The ``cpu`` engine keeps up to ``--depth`` commands
  in flight.
* A ``cpu`` engine queue thread polls for completions and uses a full
  CPU core while requests are outstanding.
* Only namespace 1 is served, and ublk user recovery is not
  implemented: if the server exits abnormally, delete the stale device
  with ``ublk del`` or by reloading ``ublk_drv``.
