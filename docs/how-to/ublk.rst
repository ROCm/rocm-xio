.. meta::
  :description: Share a user-space NVMe drive with ublk, CPU and GPU clients
  :keywords: ROCm, documentation, XIO, SPDK, ublk, NVMe, queue, doorbell, GPU

.. _ublk:

*****************************************
Share an NVMe drive through SPDK and ublk
*****************************************

In this mode the NVMe controller is taken away from the kernel NVMe
driver and owned by one user-space process, ``xio-spdk-tgt``, which is
an `SPDK <https://spdk.io>`_ target.  The target then shares the drive
three ways at once:

* **Classic block access.**  SPDK's `ublk
  <https://docs.kernel.org/block/ublk.html>`__ target exposes a namespace
  as ``/dev/ublkbN``, so filesystems, ``fio``, and any other block
  consumer keep working through the kernel.
* **User-space queues.**  A management API hands an NVMe I/O queue pair
  and its doorbells to another process.  That process builds commands,
  rings the doorbells in BAR0, and reaps completions itself, with no
  system call on the I/O path.
* **GPU-initiated I/O.**  The same API gives a queue pair to a process
  that passes it to nvme-ep's persistent GPU kernel, so the GPU issues
  the commands.

Unlike the :ref:`fio engine <fio-engine>`, this mode does not use the
rocm-xio kernel module: nothing is borrowed from the kernel NVMe driver,
because that driver no longer owns the device.

How queues are handed out
=========================

The NVMe controller can only perform DMA on memory that the process
owning it has made known to the IOMMU, so a client and the target have
to agree on memory before they can agree on a queue.

1. The client allocates memory backed by 2 MiB hugepages as a ``memfd``
   and calls ``xio_mem_register``.  The target maps the same pages,
   registers them with SPDK for DMA, and returns the address the
   controller must use for each 2 MiB chunk.
2. The client chooses where in that memory its submission and
   completion rings live and calls ``xio_queue_alloc``.  The target
   creates the queue pair on the controller with those rings and
   returns the NVMe queue ID and the BAR0 offsets of the two doorbells.
   SPDK never submits to or polls this queue pair.
3. The client maps BAR0 through sysfs and starts issuing I/O.  Data
   buffers and PRP lists also live in the registered memory.
4. ``xio_queue_free`` and ``xio_mem_unregister`` give everything back.
   If a client exits without doing so, the target notices within a
   second and reclaims its queues and memory.

.. list-table::
   :header-rows: 1
   :widths: 26 74

   * - RPC method
     - Purpose
   * - ``xio_mem_register``
     - Parameters ``path``, ``size`` and optional ``pid``.  Maps a
       hugepage-backed file for DMA; returns ``mem_id`` and one
       ``iovas`` entry per ``chunk_size`` bytes.
   * - ``xio_mem_unregister``
     - Parameter ``mem_id``.  Fails while queues still use the memory.
   * - ``xio_queue_alloc``
     - Parameters ``bdev``, ``mem_id``, ``sq_offset``, ``cq_offset``,
       ``qsize`` and optional ``pid``.  Returns ``queue_id``, ``qid``,
       ``traddr``, ``sq_doorbell``, ``cq_doorbell``, ``nsid``,
       ``lba_size``, ``num_lbas`` and ``max_xfer_size``.
   * - ``xio_queue_free``
     - Parameter ``queue_id``.
   * - ``xio_get_queues``
     - Lists the queue pairs currently handed out and their owners.
   * - ``xio_ublk_alias``
     - Parameters ``ublk_id`` and optional ``name``.  Creates the
       symlink ``/dev/xio-NAME`` (default ``/dev/xio-ublkN``) to
       ``/dev/ublkbN`` and returns its path.
   * - ``xio_ublk_unalias``
     - Parameter ``path``.  Removes an alias.

The methods are served on the target's ordinary SPDK JSON-RPC socket
next to the stock ``bdev_nvme_*`` and ``ublk_*`` methods.

Prerequisites
=============

* An SPDK build with ublk support (``./configure --with-ublk``).  SPDK
  itself is not patched.
* Linux 6.0 or newer with ``ublk_drv``, and ``vfio-pci``.
* 2 MiB hugepages for the target and for every client.
* For the GPU engine: a supported AMD GPU and the ROCm HIP runtime.
* An NVMe drive that is not mounted and can be unbound from the kernel
  NVMe driver.

.. warning::

   Unbinding a drive from the kernel NVMe driver removes its block
   devices from the system.  Identify the drive by its stable
   ``/dev/disk/by-id/`` name and PCI address first, and never do this
   to a drive that holds a mounted filesystem.

Build
=====

.. code-block:: bash

   export PKG_CONFIG_PATH=/path/to/spdk/build/lib/pkgconfig
   cmake -S . -B build -DXIO_BUILD_SPDK=ON
   cmake --build build --target xio-spdk-tgt xio-spdk-io -j "$(nproc)"

Start the target
================

Reserve hugepages and move only the chosen drive to ``vfio-pci`` with
SPDK's setup script, then start the target restricted to that drive:

.. code-block:: bash

   BDF=0000:81:00.0   # PCI address of the spare NVMe drive

   sudo PCI_ALLOWED="$BDF" HUGEMEM=4096 /path/to/spdk/scripts/setup.sh
   sudo modprobe ublk_drv

   sudo ./build/xio-spdk-tgt -s 1024 -A "$BDF" &

   RPC="sudo /path/to/spdk/scripts/rpc.py"
   $RPC bdev_nvme_attach_controller -b Nvme0 -t PCIe -a "$BDF"

Expose the namespace to the kernel for classic access:

.. code-block:: bash

   $RPC ublk_create_target
   $RPC ublk_start_disk Nvme0n1 0 -q 2 -d 128
   sudo ./scripts/xio-spdk-rpc xio_ublk_alias '{"ublk_id": 0}'
   sudo fio --name=classic --filename=/dev/xio-ublk0 --direct=1 \
     --ioengine=io_uring --rw=randread --bs=4k --iodepth=16 \
     --runtime=15 --time_based=1

The ublk driver always names its disks ``ublkbN`` and has no way to
register another name, so ``xio_ublk_alias`` gives the disk a
``/dev/xio-`` alias instead.  The target removes its aliases when it
shuts down; an alias for a disk stopped earlier with ``ublk_stop_disk``
dangles until then or until ``xio_ublk_unalias``.  ``scripts/xio-spdk-rpc``
sends one ``xio_*`` request, which SPDK's ``rpc.py`` cannot do because
it only knows SPDK's own methods.

To return the drive to the kernel NVMe driver, stop the target and run
``sudo /path/to/spdk/scripts/setup.sh reset``.

Drive a queue from user space or from the GPU
=============================================

``xio-spdk-io`` is a client of the management API.  It obtains one
queue pair and runs a workload on it with one of two engines.

.. list-table::
   :header-rows: 1
   :widths: 22 14 64

   * - Option
     - Default
     - Description
   * - ``--bdev``
     - none
     - SPDK NVMe bdev to take a queue on, for example ``Nvme0n1``.
   * - ``--socket``
     - ``/var/tmp/spdk.sock``
     - RPC socket of the target.
   * - ``--engine``
     - ``cpu``
     - ``cpu``: the calling thread builds SQEs, rings the doorbells and
       polls the CQ.  ``gpu``: nvme-ep's persistent GPU kernel does.
   * - ``--rw``
     - ``verify``
     - ``verify`` writes a pattern over the range, reads it back and
       compares.  ``check`` only reads back and compares.  ``randread``
       and ``randwrite`` run timed random I/O.
   * - ``--bs``
     - ``4k``
     - I/O size, up to 1M or the controller's maximum transfer size.
   * - ``--depth``
     - ``16``
     - Commands in flight.  Must be a power of two below ``--qsize``.
   * - ``--qsize``
     - ``64``
     - Entries in the NVMe submission and completion queues.
   * - ``--offset``, ``--size``
     - ``0``, ``64m``
     - Byte range on the device that the workload uses.
   * - ``--runtime``
     - ``10``
     - Duration of the timed modes in seconds.
   * - ``--gpu-id``
     - ``0``
     - HIP device index for the ``gpu`` engine.

.. code-block:: bash

   # A user-space process on its own queue and doorbells
   sudo ./build/xio-spdk-io --bdev Nvme0n1 --engine cpu \
     --rw verify --bs 16k --size 256m --offset 1g

   # A GPU kernel on another queue and doorbells
   sudo LD_LIBRARY_PATH=/opt/rocm/lib HSA_FORCE_FINE_GRAIN_PCIE=1 \
     ./build/xio-spdk-io --bdev Nvme0n1 --engine gpu \
     --rw verify --bs 16k --size 256m --offset 2g

The ublk device, any number of ``cpu`` clients, and ``gpu`` clients can
run at the same time; each client gets its own NVMe queue ID.  Keep
writers on disjoint ranges, because nothing coordinates them.

Test in a virtual machine
=========================

``scripts/test/vm-guest-test-spdk.sh`` builds SPDK and the two programs
inside a `qemu-tool <https://github.com/sbates130272/qemu-minimal>`_
guest, moves one emulated NVMe drive to ``vfio-pci``, and checks the
target, the ublk disk, the ``cpu`` engine, data written on one path and
read on the other, concurrent use, and reclaim after a client is killed.
The ``test-vm-spdk`` workflow runs it on pull requests.  Run it from the
root of a checkout in the guest:

.. code-block:: bash

   ./scripts/test/vm-guest-test-spdk.sh

Set ``XIO_SPDK_DIR`` to reuse an SPDK tree that is already built, and
``XIO_SPDK_TEST_GPU=1`` to add the ``gpu`` engine on a fleet whose QEMU
and GPU server let a GPU kernel's doorbell write reach the NVMe drive.
``scripts/test/qemu-tool-peer-mmio.xml`` is the fleet overlay that turns
that on, and the workflow's ``gpu`` job runs the script that way, with
``XIO_HIP_ARCH=gfx1250`` for the guest's emulated GPU.

Limitations
===========

* Every process that holds a BAR0 mapping can ring any queue's
  doorbell, and a client chooses its own LBAs.  Clients must be
  trusted; the API provides sharing, not isolation.
* Controllers that advertise the Doorbell Buffer Config command are
  refused, because SPDK switches them to shadow doorbells that a
  client writing BAR0 would bypass.
* Clients poll for completions and use a full CPU core while I/O is
  outstanding.  Interrupts are not delivered to client queues.
* The persistent GPU kernel executes one command at a time and does
  not report the NVMe completion status, so the ``gpu`` engine reports
  failed commands as successful and does not benefit from ``--depth``.
* Data buffers are host hugepages.  GPU VRAM is not registered as a DMA
  target in this mode.
* A controller reset in the target is not coordinated with clients.
