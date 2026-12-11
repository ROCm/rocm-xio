# rocm-xio VM tests: local setup

Run the same guest the `test-vm` workflow runs: qemu-tool's `xio` fleet with
the two overlays in `scripts/test/`. The guest has two rocjitsu emulated
gfx1250 GPUs, two rocm-ernic RDMA NICs, QEMU's own NVMe drive and an SPDK
vfio-user NVMe controller serving one KV namespace (NSID 1, serial `XIO-KV`).
GPU doorbells reach the NVMe BARs through QEMU's `x-peer-mmio`; the
pci-mmio-bridge is no longer used.

## 1. Install qemu-tool

qemu-tool is published from
[sbates130272/qemu-minimal](https://github.com/sbates130272/qemu-minimal).
Use the version `.github/workflows/test-vm.yml` pins:

```bash
pipx install 'qemu-tool==3.1.0'
qemu-tool check   # says what a fresh host still needs
```

## 2. Boot the fleet

`--xml` replaces the flavor's own file, so name it first; later files override
the elements they set. With a qemu-minimal checkout beside this one:

```bash
cd ~/Projects/rocm-xio
qemu-tool quick-start --flavor xio \
  --xml ../qemu-minimal/qemu/stacks/xio.xml \
  --xml scripts/test/qemu-tool-images.xml \
  --xml scripts/test/qemu-tool-peer-mmio.xml
```

`scripts/test/qemu-tool-images.xml` pins the container images. Bump its tags
together, to a dated `<date>.g<ci-commit>` tag from the CI images publish,
never to `:latest`. The one guest is `xio-1`.

## 3. Copy the checkout in and run a test

The guest scripts build rocm-xio before loading amdgpu, then bring the GPU up
with `amdgpu-probe` and run the endpoint's ctest label. Pick one of `ep`,
`nvme`, `kv`, `rdma` or `sdma`:

```bash
tar -c --exclude=./build --exclude=./.git . | \
  qemu-tool ssh xio-1 'mkdir -p rocm-xio && tar -x -C rocm-xio'
qemu-tool ssh xio-1 'KV_NSID=1 ./rocm-xio/scripts/test/vm-guest-test-kv.sh'
```

Set `SKIP_GPU=1` for a build-only run. `vm-guest-test-nvme.sh` finds QEMU's
drive by its model string and `vm-guest-test-kv.sh` finds the SPDK controller
by serial; override with `ROCXIO_NVME_DEVICE` or `KV_SERIAL`.

## 4. Run a single KV store by hand

```bash
qemu-tool ssh xio-1 'ctrl=$(grep -l XIO-KV /sys/class/nvme/nvme*/serial | \
             xargs dirname | xargs basename); \
  sudo ROCXIO_LOG_LEVEL=3 HSA_FORCE_FINE_GRAIN_PCIE=1 \
    timeout --kill-after=5 30 ~/rocm-xio/build/xio-tester nvme-ep \
    --controller /dev/$ctrl --namespace 1 \
    --kv-op store --key testkey0 \
    --write-io 1 --batch-size 1 \
    --value-size 4096 --data-buffer-size 4096'
```

## 5. Logs and teardown

```bash
qemu-tool compose logs --no-color > compose.log
qemu-tool compose down --volumes
```
