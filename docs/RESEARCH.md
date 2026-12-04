# Cloud-Mac rental research (prices as shown Dec 3 2026) — for building the Glasses AI iPhone app

## Hard constraints that decide everything
1. **Meta DAT 1.1 needs Xcode 26.4+** (Meta's Setup page and CameraAccess README). **Xcode 26.4 needs macOS Tahoe 26.2+** — it cannot
   be installed on Sequoia (Apple: https://developer.apple.com/xcode/system-requirements/). So any host stuck on Sequoia is out.
2. **No rented Mac can install to a physical iPhone over USB** (nobody offers USB passthrough; Xcode's wireless pairing needs the phone
   on the Mac's LAN). So the only workable ways to get the app onto Jorge's iPhone are:
   - **Build an unsigned `.ipa` in the cloud → install it from Windows with Sideloadly** using a *free* Apple ID (7-day signature, auto-refresh
     possible). Needs the **Bluetooth Classic flavor** (`GlassesAIFree`) because Apple gives free Apple IDs no Hotspot/Wi-Fi-info entitlements
     (Meta maintainer confirmation: https://github.com/meta/meta-wearables-dat-ios/issues/276).
   - **Paid Apple Developer Program ($99/yr)** → Wi-Fi flavor, 1-year signing; install via Sideloadly, or TestFlight/Xcode from the Mac. (Meta says
     the DAT currently can't be published on the App Store; release channels are Meta's own test distribution.)

## Options
| Option | Price shown (USD unless noted) | Minimum commitment | macOS / Xcode 26.4 OK? | Put app on iPhone? | URL |
|---|---|---|---|---|---|
| **GitHub Actions `macos-26` runner** (not a rental, but does the same job) | **Free for public repos**; private repos $0.062 per macOS minute (≈ $1 per 15-min build) | none (per minute, rounded up) | **Yes** — macos-26 image ships Xcode 26.4.1 (symlinked 26.4) | Download unsigned IPA → Sideloadly | https://docs.github.com/en/billing/reference/actions-runner-pricing · https://github.com/actions/runner-images/blob/main/images/macos/macos-26-arm64-Readme.md |
| **Codemagic** (CI) | 500 free macOS-M2 build min/month on personal accounts | none | Yes (picks Xcode versions) | Unsigned IPA artifact → Sideloadly | https://codemagic.io/pricing/ |
| **MacinCloud — Managed Server** (remote desktop) | M1 $29/mo (Sequoia only → **too old**), **M2 $32/mo (Sequoia or Tahoe)**, **M4 $35/mo (Tahoe 26 or 27)**, 16 GB RAM, Xcode pre-installed (version depends on the macOS image — verify it is 26.4+, else install it) | monthly subscription (cancel before renewal). Plans have an hours-per-day limit; overage $1/hr | Yes on Tahoe image | No USB; build IPA, download, Sideloadly | https://www.macincloud.com/pages/managed.html · https://support.macincloud.com/support/solutions/articles/8000007778-how-is-server-usage-tracked-and-calculated- |
| MacinCloud — Pay-As-You-Go | advertised "$1/hour or $4/day" | prepaid credits expire after 60 days idle, non-refundable | The PAYG checkout page only lists very old OS X versions (El Capitan…) → **not usable for Xcode 26** | – | https://www.macincloud.com/checkout/payg.html |
| **AWS EC2 Mac** (dedicated host) | mac2 (M1) ≈ **$0.65/h**, M4 ≈ $1.23/h (third-party tracker; AWS page confirms Mac Dedicated Hosts exist) | **24-hour minimum host allocation** → ≈ **$15.60** minimum for M1, ≈ $29.5 for M4; you pay while the host exists | Yes (Tahoe AMIs) | No USB; same IPA route. Needs an AWS account + Mac host quota; more setup work | https://aws.amazon.com/ec2/instance-types/mac/ · https://aws.amazon.com/ec2/dedicated-hosts/pricing/ |
| **MacStadium** (bare-metal hosted Macs) | M2 mini 8 GB **$109/mo**, M4 mini 16 GB **$149/mo**, up to $449 (Mac Studio) | monthly or annual; account + quote in their portal; Orka is enterprise CI | Yes (latest macOS) | No USB; same IPA route | https://www.macstadium.com/pricing |
| **Scaleway Apple silicon** | M1 8 GB €0.11/h (€75/mo), M2 €0.17/h, M4 €0.22/h | **24-hour minimum lease** (≈ €2.64 for M1) | **No** — images are only macOS 13/14/15 (Sequoia); Xcode 26.4 can't run | – | https://www.scaleway.com/en/pricing/apple-silicon/ · https://www.scaleway.com/en/developers/api/apple-silicon/os |

## Recommendation (cheapest workable end-to-end)
**$0 path (recommended):** GitHub Actions public repo builds the unsigned IPA (free) → Sideloadly on the Windows laptop installs it on the iPhone with a
free Apple ID (free). **Total: $0**, plus a few cents of AI API usage. Cost: re-sign every 7 days (Sideloadly auto-refresh helps), Bluetooth-Classic
camera quality (lower fps/resolution), and the unverified question of whether Classic streaming works on the Adventurer.

**If Jorge insists on a rented Mac** (e.g. wants to open Xcode and debug interactively): **MacinCloud Managed M2 Tahoe, $32 for one month** (M4 $35),
cancel after the first month → **≈ $32–35 total**. (AWS EC2 Mac is ≈ $16 for the 24-h minimum but is much more setup — AWS account, dedicated-host
quota request, SSH/VNC tunnelling, and it's easy to forget to release the host.)

**If Classic streaming fails on the glasses** (no frames): add the **$99 Apple Developer Program** membership, build the `GlassesAI` (Wi-Fi) target
with that team, and install from Xcode/TestFlight or Sideloadly. Total ≈ $99 (+ $0–35 for the build host).

## Not purchased / nothing signed up
No account was created and no payment was entered anywhere during this research.
