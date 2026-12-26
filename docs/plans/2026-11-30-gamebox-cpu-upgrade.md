# gamebox CPU upgrade (i7-7700K → Ryzen 9 5900X) and XMP memory test

Status: **parked plan**, nothing bought. Researched 2026-11-30 for the
eternal-machinery CI pool (bead eternal-machinery-bq50q has the CI numbers).
Prices are a snapshot from Cyber Monday 2026 and will move; re-check before
ordering.

## Why

gamebox's three em-ci runners are CPU-bound, not memory- or disk-bound:

- Each runner (3 CPU / 5 GiB cap, `hosts/gamebox/em-ci.nix`) was
  CFS-throttled in 20-27% of its 100 ms periods (2026-11-30, ~32k of 120k).
  Container memory PSI was seconds in total; IO pressure small.
- Elixir job ~23-25 min on gamebox. A five-shard trial cut it to 20.5 min but
  retries went 33% → 75% (timing tests flaking on 3 CPUs) and was reverted.
- The queue model says a 4th runner cuts weekly waiting 12 h → 3 h; 8 threads
  cannot carry one.

RAM-only or SSD upgrades give ~0 CI gain. A new AM5/DDR5 platform is
$720-1,000+ because 32 GB DDR5 is ~$420-550 (DRAM shortage; TrendForce expects
tight supply through 2027). An AM4 12-core that reuses the DDR4 is the value
pick: ~3.5x the multi-core throughput of the 7700K (Cinebench R23 ~21k vs ~6k),
enough for 4 runners at 4 CPUs and five shards (estimated Elixir job ~15 min,
not benchmarked). Gaming is the same or better; the 1080 Ti stays the limit.

## Current parts (kept unless noted)

| Part | Model | Verdict |
|---|---|---|
| CPU | Intel Core i7-7700K | **replace** (resale ~$45-65) |
| Board | ASUS ROG Maximus IX Hero (Z270), BIOS 0906 | **replace** (resale ~$75-120; CPU+board bundle ~$120-180) |
| Cooler | Corsair Hydro H100i v2 (240 mm AIO) | keep with an AM4 bracket, or replace (below) |
| RAM | G.Skill TridentZ RGB 2x8 GB DDR4-3200 CL16, `F4-3200C16-8GTZR`, single rank, in A1/B1, **running at 2133 (XMP off)** | keep |
| SSD | Samsung 960 Pro 512 GB NVMe | keep (SMART 2026-11-30: 3% used, 0 media errors, 703 power-on hours) |
| GPU | Gigabyte Aorus GTX 1080 Ti 11G (293 mm) | keep (driver 580 is the last Pascal branch, LTS to ~2028) |
| PSU | Corsair RM1000x 1000 W | keep |
| Case | Cooler Master CM Storm Scout 2 Advanced | keep |

### PSU (RM1000x)

- Every revision has at least two EPS 4+4 cables (2015 `CP-9020094`: 2;
  2021 `CP-9020201`: 3; 2024 `CP-9020271`: 2). One 8-pin is enough for a
  stock 5900X. Read the `CP-902xxxx` number off the label to know which.
- Load: 5900X 142 W PPT + 1080 Ti 250 W + ~50 W ≈ 450 W peak, and CI and
  gaming never run together (em-ci-pause). Far under 1000 W.
- No recall for this model. Corsair extended RMx warranty to 10 years in April
  2016, so a 2017 purchase is covered into 2027 (keep the invoice).
- Wear is likely low: the SSD shows only 703 power-on hours, so the box ran
  little before it became the CI host.

### Case (Storm Scout 2 Advanced)

- ATX and mATX both fit. Top mount takes 2x120 mm, which is where the 240 mm
  radiator almost certainly sits. Check the new board's top edge, VRM heatsink
  and EPS plug clear the radiator.
- GPU clearance is 287 mm with the HDD cage, 399 mm without; the 293 mm
  1080 Ti means the cage is already out.
- Front USB 3.0 is one 19-pin header: both boards below have one. Max air
  cooler height 162 mm.

### Cooler (H100i v2 on AM4)

- The H100i v2 does **not** reuse the stock AMD clips (Corsair says so); it
  needs Corsair's AM4 kit **CW-8960046** ($4.99,
  <https://www.corsair.com/us/en/p/accessories/cw-8960046/am4-amd-retention-bracket-kit-for-hydro-series-coolers-cw-8960046>),
  out of stock at Corsair, Newegg, Amazon and eBay on 2026-11-30. Ask
  Corsair support.
- Alternative: Asetek AM4/AM5 premium retention kit `35-150-1000056`, $12, in
  stock at
  <https://www.asetek.com/simsports/us/product/retention-kit-amd-am4-5-black-electro-premium/>.
  The H100i v2 is an Asetek gen-5 pump, so it is plausible, but Asetek does
  not list Corsair by name.
- Or replace with a dual-tower air cooler, ~$35-45 (e.g. Thermalright Phantom
  Spirit 120 SE, 154 mm tall; the front fan may need raising to clear the tall
  TridentZ RGB DIMMs). That removes a 9-year-old pump from a 24/7 CI box.

## Shopping list (prices 2026-11-30, before tax)

### CPU: Ryzen 9 5900X (12C/24T, AM4, no cooler in box)

| Source | Price | Notes |
|---|---|---|
| eBay used (sold listings, Nov 2026) | **$225-230** | buy from a seller with returns; inspect pins |
| Newegg marketplace refurbished, item `13C-010J-00004` (Bolt Electronics) <https://www.newegg.com/p/13C-010J-00004> | $241.57 | ships from Hong Kong, 30-day returns, no AMD warranty |
| Newegg marketplace OEM, item `274-000M-001X2` <https://www.newegg.com/p/274-000M-001X2> | $253.62 incl. shipping | Hong Kong seller, warranty unclear |
| Newegg retail SKU `N82E16819113664` <https://www.newegg.com/p/N82E16819113664> | $269.00 | condition is "Used - Like New", not new |

Newegg itself does not sell the 5900X any more (open box out of stock), so
there is no warranty reason to pay its marketplace premium. Ceiling: ~$230
used, ~$255 for a new OEM part from a reputable seller.

### Board: B550, DDR4, sold and shipped by Newegg

| Board | Price | Notes |
|---|---|---|
| MSI B550M PRO-VDH WIFI (mATX) <https://www.newegg.com/p/N82E16813144331> | **$89.99** | 8-pin EPS, 1 GbE, Wi-Fi 5, 2x M.2, Flash BIOS button; on G.Skill's QVL for this RAM kit; min BIOS for 5900X 7C95v24 |
| ASUS TUF GAMING B550-PLUS WIFI II (ATX) <https://www.newegg.com/p/N82E16813119518> | **$119.99** (was $149.99) | 8+4 EPS, 2.5 GbE, Wi-Fi 6, 2x M.2, BIOS FlashBack; min BIOS 0303 |
| Gigabyte B550 AORUS ELITE AX V2 (ATX) <https://www.newegg.com/p/N82E16813145248> | $165.99 | strong VRM, hard to justify over the TUF |

MSI B550-A PRO ($254) and ASRock B550 Pro4 ($172) were marketplace-only and
overpriced. Both shortlisted boards can flash BIOS without a CPU.

### Totals

| Build | Total |
|---|---|
| eBay 5900X + MSI PRO-VDH + new air cooler (~$40) | **~$355** |
| eBay 5900X + ASUS TUF + Asetek kit ($12), keep the AIO | ~$357 |
| eBay 5900X + MSI PRO-VDH + Corsair bracket ($5), if found | ~$320 |

Selling the 7700K and board returns ~$90-140 net. **Decision rule:** buy if
the all-in stays under ~$350-400 and no PSU or RAM purchase is needed; skip
otherwise.

## XMP memory test (on the current Z270, before the swap)

The RAM runs at 2133 MT/s because XMP was never turned on. Turning it on is a
free memory-speed gain now and rehearses the D.O.C.P./A-XMP step for the new
board. The test has two parts with different hands-on needs.

### What needs a person at the machine

Only the BIOS change. gamebox runs headless on an HDMI dummy plug, so the BIOS
needs a real monitor and a USB keyboard, once:

1. Wait until the runners are idle (or accept that the reboot kills running
   jobs; the CI retries them).
2. `sudo systemctl reboot --firmware-setup` (or press Del at POST).
3. F7 (Advanced Mode) → **Extreme Tweaker** → **Ai Overclock Tuner: XMP**.
   The profile should read DDR4-3200 16-18-18-38, 1.35 V.
4. F10, save and exit. The box boots NixOS as usual and can go back on the
   dummy plug.

If it does not POST, the board retries and falls back on its own, then offers
an F1 "overclocking failed" prompt; otherwise press the **Clear CMOS** button
on the rear I/O. Both restore 2133.

### Hands-free option: userspace memtester over SSH (agent can run this)

After the BIOS change, an agent can do the rest over SSH. Nobody may start a
Sunshine stream during the test: a stream ending runs
`stop em-ci-pause.service`, which brings the runners back on top of the
locked memory.

```bash
ssh gamebox
# confirm XMP took: expect "Configured Memory Speed: 3200 MT/s"
D=$(nix build --no-link --print-out-paths nixpkgs#dmidecode)/bin/dmidecode
sudo $D -t 17 | grep -E 'Locator:|Configured Memory Speed'
M=$(nix build --no-link --print-out-paths nixpkgs#memtester)/bin/memtester

# pause the runners. This stops the containers at once and kills running
# jobs, so wait until all three are idle first. The stop is --no-block:
# wait until none is active before locking memory.
sudo systemctl start em-ci-pause.service      # 8 h ceiling, then auto-resumes
systemctl is-active 'container@em-ci-*'       # repeat until none says active

# size from what is actually free, leaving 2 GiB for the desktop, Sunshine
# and the NVIDIA driver (zram swap costs RAM too); 4 instances, since
# memtester is single-threaded
avail=$(awk '/MemAvailable/ {print int($2/1048576)}' /proc/meminfo)
per=$(( (avail - 2) / 4 )); echo "testing 4 x ${per}G"

# transient units, so the test survives the SSH session ending; must be
# root, or mlock silently shrinks the region to a few MB
for i in 1 2 3 4; do
  sudo systemd-run --unit=memtest-$i --collect -p MemorySwapMax=0 \
    $M ${per}G 3
done
```

Check later (1-2 h):

```bash
for i in 1 2 3 4; do systemctl show -p ActiveState,Result,ExecMainStatus memtest-$i; done
journalctl -u 'memtest-*' | grep -E 'locked|FAILURE'
sudo systemctl stop em-ci-pause.service       # resume the runners
```

- **Pass** only if every unit finished with `Result=success` and
  `ExecMainStatus=0`, every `got ... locked` line shows the full size
  requested, and there is no `FAILURE` line. A unit killed by the OOM killer
  or a shrunk region writes no `FAILURE` line, so a clean grep alone is not a
  pass. (`--collect` drops the unit's state once it stops; read the journal
  if `systemctl show` finds nothing, and look for a `Main process exited`
  line with a non-zero status.)
- Coverage: roughly 11 of 16 GiB. The rest is held by the kernel,
  nix-daemon, Plasma/Sunshine and page cache and cannot be locked.
- Time: 1 GiB, one loop, took 5 min at `nice 19` with CI running (load ~8.7,
  2026-11-30). With the runners paused, expect very roughly 1-2 h for 3 loops.
  Not measured on an idle box.
- What it misses compared to Memtest86+: the memory the OS holds (any
  physical page under the kernel is never tested), physical-address-aware
  patterns (it sees virtual addresses), and Memtest86+'s refresh/hammer and
  bit-fade tests. It still exercises the bus at the new speed, which is where
  an unstable XMP profile usually shows up.
- Follow it with a soak: a normal day of CI with
  `journalctl -k | grep -iE 'mce|machine check|edac'` clean and no new class
  of test crashes.

### Thorough option: Memtest86+ (needs the monitor for a second visit)

This PR adds `boot.loader.systemd-boot.memtest86.enable = true;`
(`hosts/gamebox/hardware.nix`), so after a gamebox switch, **with a person and
a monitor at the box** (Memtest86+ loops until reset; nothing remote brings
gamebox back, and it is the primary CI pool):

1. Wait until the runners are idle (the reboot kills running jobs).
2. `sudo systemctl reboot --boot-loader-entry=memtest86.conf` (one-shot; the
   next boot returns to NixOS).
3. Let it run **4 passes** (~20-30 min per pass for 16 GB, ~1.5-2 h). Results
   show only on the monitor; any error is a fail.
4. Reset the machine. NixOS boots and the runners start on their own.

The cheapest combination: plug in the monitor once, set XMP, and pick
Memtest86+ from the boot menu in the same visit; come back two hours later to
read the screen.

### Rollback

- Errors in either test: BIOS → Ai Overclock Tuner back to **Auto** (2133).
- Middle ground: keep XMP timings but set DRAM Frequency to 3000 or 2933 and
  test again.

## Swap checklist (when the parts arrive)

1. Photograph the PSU label (`CP-902xxxx`), find the invoice and the spare
   EPS cable.
2. Have the cooler mount in hand (CW-8960046, Asetek kit, or air cooler).
3. Flash the latest stable BIOS for the **exact** board with **BIOS
   FlashBack** (ASUS: BIOSRenamer + FlashBack button; MSI: rename to
   `MSI.ROM` + Flash BIOS button), 24-pin and 8-pin connected, no CPU needed.
4. RAM in **A2/B2**. First boot at defaults.
5. Enable **D.O.C.P.** (ASUS) or **A-XMP** (MSI) for DDR4-3200, then repeat
   the memory test above. Leave PBO and Curve Optimizer off.
6. NixOS: `hardware.cpu.amd.updateMicrocode = true;`, drop
   `hardware.cpu.intel.updateMicrocode` and `kvm-intel` (→ `kvm-amd`), review
   `availableKernelModules` and interface names (the onboard I219-V
   `enp0s31f6` goes away with the Z270 board; `streaming.nix` pins
   Wake-on-LAN to it, so rename that; `externalInterface = null` in em-ci.nix
   already copes). Re-check the
   `performance` governor choice on `amd_pstate`. UEFI boot entry may need
   re-registering (`canTouchEfiVariables` handles it on switch).
7. Network: gamebox is reached over Wi-Fi through the add-in **AX210** PCIe
   card (`wlp3s0`); its NetworkManager profile is not in this repo. Move the
   AX210 to the new board, and on the mATX MSI check a slot is still free
   below the 1080 Ti. Before unplugging the monitor: `nmcli` shows the
   network up and `tailscale ping gamebox` answers from another host.
   First boot on a new board has no NVRAM entry and uses the fallback
   `\EFI\BOOT\BOOTX64.EFI` (present on the ESP, checked 2026-11-30).
8. The 5900X has no iGPU: display stays on the 1080 Ti (dummy plug).
9. Re-measure, then grow: 3 runners → 4 runners at `cpus = 4`, then a
   five-shard trial, tracking retry rate as in bq50q. Consider 32 GB RAM only
   if 4+ runners show memory pressure.
10. Keep the old CPU and board for a week of real CI before selling them.
