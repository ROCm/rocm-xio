.. meta::
  :description: ROCm XIO documentation
  :keywords: ROCm, documentation

************************
ROCm XIO documentation
************************

ROCm XIO provides an API for Accelerator-Initiated IO (XIO)
for an AMD GPU ``__device__`` code.
It enables AMD GPUs to perform direct
IO operations to hardware devices without CPU intervention.

.. note::

  ROCm XIO is in beta. Running production workloads is not recommended.

.. grid:: 2
  :gutter: 3

  .. grid-item-card:: Install

    * :doc:`Build and install ROCm XIO </install/building>`
    * :doc:`Install the kernel module </install/kernel-module>`

  .. grid-item-card:: How to

    * :doc:`Run tests <how-to/testing>`
    * :doc:`Run VM-isolated tests <how-to/vm-testing>`
    * :doc:`Use the fio engine <how-to/fio-engine>`
    * :doc:`Share an NVMe drive through SPDK and ublk <how-to/ublk>`

  .. grid-item-card:: Conceptual

    * :doc:`Memory modes, allocation, and coherence <conceptual/memory-modes>`
    * :doc:`The test-ep software endpoint <conceptual/test-ep>`

  .. grid-item-card:: Reference

    * :doc:`Examples <reference/examples>`
    * :doc:`Performance measurements <reference/performance>`
    * :doc:`fio engine benchmark results <reference/fio-engine-results>`
    * :doc:`Endpoints <reference/endpoints>`
    * :doc:`Environment variables <reference/environment-variables>`
    * :doc:`API reference <reference/api>`

To contribute to the documentation, refer to the `Contributing guide`_ in the
GitHub repo.

You can find licensing information on the :doc:`License <license>` page.

.. _Contributing guide: https://github.com/ROCm/rocm-xio/blob/main/CONTRIBUTING.md
