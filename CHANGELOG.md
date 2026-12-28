# Changelog

Notable changes to DockZ. The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/);
versions follow [Semantic Versioning](https://semver.org/). Each release's notes on GitHub
are taken from its section here.

## [Unreleased]

### Added
- DockZ warns before a VM runs out of memory or disk space: a badge in the window's header, a
  line in the menu bar and a notification, with what is left and what to do. It checks the
  Docker VM and Alpine machines every 30 seconds, window open or not (machines from a cloud
  image cannot be checked). A VM that fills up faster than that can still hang first.
- Checkboxes in Containers, Images, Volumes and Networks: tick several rows (or a whole stack) to
  start, stop, restart or remove them together.
- After the VM or Docker restarts, DockZ names the containers that ran before and did not come
  back, with a Start All button.
- A published port that another app has is marked on its container, with the app's name, also
  when that app only takes `localhost`.

### Changed
- When Docker stops answering and DockZ restarts the VM, the message says if the VM was low on
  memory or disk at the last check, and `host.log` keeps that
  reading, also when the VM stopped by itself.
- A failed operation shows as a banner that goes by itself instead of a dialog that blocks the
  window.
- Clicking a port opens the browser only when it speaks HTTP. The address of any other port (a
  database) is copied.
- Prune and Clean Up show the list of what will be removed and wait for you to confirm. Only what
  is listed is removed.
- Removing a network, a VM snapshot, a base image or the docker command asks first.

### Fixed
- Pruning networks no longer takes the networks of stopped containers, which could not start
  again without them.
- One unanswered request to Docker no longer closes every published port for a few seconds.

## [0.4.0] - 2026-12-22

### Added
- **Update & Restart**: DockZ installs its own new version when you press the button (Settings →
  About, the badge next to the version, the menu bar or the notification). It asks first,
  because all containers and Linux machines stop while it restarts. The download must carry
  DockZ's signature, and if the new version does not start, the old one is put back by itself.
  Where DockZ cannot replace itself (opened from the disk image, or no right to change the app)
  it opens the release page.

### Changed
- When macOS does not let DockZ show notifications, `host.log` says which permission is set.

## [0.3.1] - 2026-12-22

### Added
- DockZ tells you about its own new versions: a notification (once per version), a line in the
  menu bar and a badge next to the version in the window. They open the release page. DockZ
  never downloads or replaces itself. It asks GitHub when it opens and once a day, with nothing
  about you in the request. Settings → About has **Check Now** and a switch to turn it off.
  Versions before this one cannot tell you, so this update is still by hand.

### Fixed
- **Project homepage** in Settings opened a page that no longer exists.

## [0.3.0] - 2026-12-22

### Added
- Extensions page: install optional tools into the Docker VM, downloaded only when you turn
  one on. Tailscale and Cloudflare Tunnel are the first two. DockZ fetches the publisher's
  latest release, checks it against the publisher's SHA-256 (a release without one is
  refused), sends it into the VM and checks it again there. Extensions run as hidden VM
  services, not containers, so they never appear in your container list. The card shows the
  version and the space it uses in the VM. Removing an extension deletes its programs,
  sign-in and log from the VM and trims the space from `disk.img`.
- Extension updates. DockZ looks for new versions when it opens and once a day, and tells you
  with a notification (once per version), a dot on Extensions, a button on the card and a line
  in the menu bar. Press **Update to …** and your sign-in, joined containers and addresses stay
  as they are. The new version must prove itself: its programs run, it answers, and it is
  connected again as the same node. If not, DockZ goes back to the version you had by itself
  and says why. With Quick tunnels only the first of these can be checked, and addresses in use
  stay on the old version until the VM restarts, so they do not change. The version replaced is kept for a day or until the VM restarts, then deleted
  and its space given back to the Mac, along with anything an unfinished install left behind.
  **Update automatically** on the Extensions page is off by default, and never retries a version
  that failed.
- Each way of sharing has its own buttons on every container: one to turn it on or off, and,
  while it is reachable, **Team link** or **Public link** to copy or open its address. The
  buttons are there before the extension is: a click then says what is missing (not installed,
  not signed in) and takes you to the Extensions page. Turning on the second way for the same
  container asks first, because together they open a path from the internet through that
  container into your tailnet.
- The menu bar shows what can be reached from outside your Mac right now, for example
  "Shared: 3 in tailnet, 1 public".
- Compose services can share themselves with the labels `dockz.tailscale=join` and
  `dockz.cloudflare=join`. A label that comes with the image does not count, so an image you
  pull can never make itself public.
- Share containers with your team over Tailscale, without making them public. Sign in from
  the Tailscale card (Tailscale's own servers, or your Headscale with the Login server field)
  and the VM joins your tailnet as `dockz-<your Mac>`. Nothing is shared by default: click the
  Tailscale icon on a container, or turn on Sharing on its page, and pick its ports. Each port
  gets an address like `dockz-mac.your-tailnet.ts.net:8080`, its own port when free, else one
  from 20000 up, and keeps it across restarts. Inside the VM a fence keeps the tailnet away from everything else:
  ports Docker publishes stay unreachable from the tailnet, and only shared containers can
  reach tailnet machines. Sharing keeps working with no DockZ window open.
- Make a container public on the internet with Cloudflare Tunnel, two ways to pick from on the
  Cloudflare card. **Sign in with Cloudflare…** opens Cloudflare's sign-in page in your browser,
  where you pick a domain. There is no API token to create or paste. DockZ makes one tunnel for
  this Mac and runs it in the VM, and a public container gets
  `https://<container name>.<your domain>`, the same across restarts. **Use Quick tunnels** needs
  no account: each public port gets a random `https://….trycloudflare.com` address, meant for
  testing. DockZ keeps one address ready in advance, so a link shows up about as soon as you
  click instead of after the 5-15 s Cloudflare takes to hand one out and publish it. A container
  that restarts with a new IP keeps its link. The address changes only when its tunnel restarts
  (or the VM does), and an address that served one container is never given to another. Nothing is public by default: click the globe on a
  container. Only ports that answer HTTP or HTTPS are offered, the first one by default, and you
  can tick more (and, signed in, rename the address) on the container's page. DockZ adds and
  removes the DNS records itself and never touches a record it did not make. A record the
  sign-in may not delete is listed on the card for you to delete in the dashboard. Signing out
  or removing the extension deletes the tunnel. The sign-in stays in the VM, and no Cloudflare
  token is kept on the Mac.

### Fixed
- Stopping the Docker VM takes about 4 s instead of 9 s. The vsock relays left their open
  connections running when they stopped, so dockerd waited its full 5 s for the app's
  Docker connections to close. The VM also no longer writes its clock back on shutdown
  (0.9 s), since DockZ sets it from the Mac's at every boot.
- Starting the Docker VM: the network comes up about 1 s sooner (the guest skips IPv6
  duplicate address detection, nobody else is on its network), the root partition is grown
  only when the disk got bigger, not on every boot, and DockZ notices the engine is up
  within a quarter second instead of up to 2 s later.
- Pages showed old data, or "No containers yet", while the Docker VM was stopped, and their
  buttons did nothing. Every part of the window now follows one engine state, the moment it
  changes. With the VM down, Monitor, Containers, Stacks, Images, Volumes and Networks say so
  and offer Start VM, and Extensions shows only what is installed. An action that cannot run
  says why. An engine that does not answer is no longer shown as an empty one: a remote that
  cannot be reached says so, and lists stay while dockerd restarts. Stopping the VM no longer
  covers the window while you work on a remote engine.
- Signing out of Cloudflare while the VM was stopped made DockZ forget the account and left
  its tunnel and DNS records at Cloudflare. It is now refused until the VM can answer.
- Containers could lose the internet after the Mac switched networks (waking up, Wi-Fi ↔
  Ethernet, a VPN reconnecting) while the Mac itself was online, until the VM restarted.
  macOS picks the VM network's outbound interface when the network is created and keeps it.
  DockZ now checks each running VM's outbound path when the Mac's network changes, when it
  wakes and every two minutes. When a VM cannot reach the internet but the Mac can, DockZ
  gives it a fresh NAT attachment: the VM keeps running, its IP and published ports stay, and
  macOS picks the outbound interface again. Repairs are rate-limited and logged in host.log.
  Settings → Integration has a switch for it (on by default). Cloud-image machines are not
  covered yet: they have no vsock shell to run the check in.

## [0.2.6] - 2026-12-07

### Fixed
- Published ports could stop answering on `localhost`, all at once, and stay dead: every
  connection hung until it timed out. DockZ relayed them to the VM's IP through the Mac's
  routing table, and VPN clients or network changes can delete the Mac's route to the VM
  network. TCP ports now go to the guest over vsock (a new agent on port 2379, which reaches
  existing VMs at their next start), so they no longer depend on that route or on the VM's
  IP. UDP ports still use the VM's IP, but pinned to the VM's network interface, which keeps
  working without the route. A port DockZ cannot listen on (another app holds it) is now
  noted in host.log, and a changed VM IP is picked up within seconds instead of never.
- The terminal, provisioning and kubeconfig fetch of Linux machines hung the same way when
  the Mac's route to the VM network was gone. DockZ's ssh to a machine now connects through
  the VM's network interface directly, so it keeps working without that route. `kubectl` on
  the Mac did too: a cluster master's kubeconfig named the machine's IP. It now points at a
  `127.0.0.1` port that DockZ forwards to the machine's API server over that interface (with
  `tls-server-name: kubernetes`, so TLS still verifies). Existing kubeconfigs are rewritten at
  the machine's next start, and the port stays the same across restarts. The kubeconfig
  (cluster-admin credentials) is now readable by your user only.
- A published port whose binding changed (e.g. `-p 8080:80` to `-p 192.168.64.5:8080:80`)
  was down for up to 10 s: DockZ bound the new listener before the old one had released the
  port. UDP ports published on a specific guest address now go to that address.
- When DockZ updated its files inside an existing VM, the update never reported back and a
  shell session (with a DockZ thread) stayed open until the VM shut down. The delayed service
  restart kept the session's socket, and DockZ waited for the socket to close. Commands DockZ
  runs in a guest now finish when their output ends or after 30 s, whatever they leave running.

## [0.2.5] - 2026-10-12

### Fixed
- The VM's clock fell behind after the Mac slept — hours to days — so database `now()`,
  logs and signed requests (S3, TLS, JWT) were wrong until DockZ restarted. A VM is frozen
  while the Mac sleeps and nothing set its time again. DockZ now sets the time of the Docker
  VM and running Alpine machines when the engine comes up, when the Mac wakes, when its clock
  or time zone changes, and every minute; the guest also runs its own NTP client (ntpd), which
  keeps correcting the clock — more slowly — even while DockZ is not responding. Corrections
  are noted in host.log.
- With the time zone set to follow the Mac, changing the Mac's time zone now reaches the VM
  right away instead of at the next restart.

## [0.2.4] - 2026-10-08

### Changed
- The README banner and the site's sharing image said "~5 MB" and "zero dependencies"; they
  now say ~8 MB and no Electron, and the download size reads ~4 MB (it had said 3.5 MB).

### Fixed
- DockZ kept a CPU core busy (about 75%, for hours) after anything that runs the builder VM —
  shrinking the disk, building the Docker image or a machine base image — until it was quit.
  The console reader stayed installed after the builder VM powered off and spun on end of file.
  Every pipe and console reader now stops by itself at end of file.

## [0.2.3] - 2026-10-07

### Changed
- Quitting DockZ (menu bar Quit, ⌘Q, the Dock, or logout) now shows a "Shutting down
  DockZ…" window listing the Docker engine and Linux machines being stopped, with a check
  as each one finishes, instead of seeming frozen for the seconds a clean VM shutdown takes.

- Monitor's disk card shows space used against the disk limit (orange from 80%, red from
  95%) instead of against the filesystem size, with how much space is free on the Mac.
  Settings shows the Mac's free space too.

### Fixed
- The disk limit is now enforced when it is lowered. Before, the VM disk only ever grew, so
  a disk created at 64 GB kept using up to 64 GB after the limit was set to 16 GB. Apply &
  Restart now stops Docker, shrinks the disk offline to the new limit and starts Docker
  again. A safety copy is kept until the shrink succeeds. If the data does not fit, the
  disk is left as it is and the message says which limit would fit. `DockZ shrink-disk`
  does the same from the terminal while DockZ is closed.
- `docker run` (without `-d`), `docker exec` and other attached commands lost any output
  printed more than half a second after they started: `sh -c 'echo start; sleep 3; echo
  end'` showed only "start". The VM's socket relay closed the stream half a second after
  the docker CLI finished sending input. Existing VMs get the fix at their next start: DockZ
  now brings the VM's own DockZ service files up to date with the app on every boot (boot
  files excluded), so later fixes to them reach existing disks too.
- Opening DockZ while its menu bar icon is hidden (a crowded menu bar or the notch) did
  nothing, so the app looked frozen. Opening it again from Finder, Spotlight or Launchpad
  now always shows the dashboard (restoring it if minimised), and a launch you start
  yourself opens it too; only Launch at Login still starts quietly in the menu bar.

## [0.2.2] - 2026-10-07

### Added
- Homebrew cask in this repository: `brew tap nextage-soft/dockz https://github.com/nextage-soft/dockz`
  then `brew install --cask nextage-soft/dockz/dockz`. Releases now also attach a stable-named
  `DockZ.dmg` that the cask installs.
- Vietnamese README (`README.vi.md`) and website (`/vi/`, with `hreflang` links and a
  language switch).
- 34-second intro video on the website (muted, in English and Vietnamese).

### Changed
- New screenshots (v0.2.1, demo data only) in the README and on the website, including
  Monitor and the TLS / Secure Enclave environment editor.
- Architecture diagram no longer claims zero external Swift dependencies (TLS uses Apple's
  swift-nio-ssl) and shows Monitor, the VM watchdog and remote engines.
- Local builds take their version from the latest git tag and the commit count instead of
  a hardcoded 0.1.0.

### Fixed
- A data folder whose path made `docker.sock` longer than macOS allows (103 bytes) left the
  docker CLI without a socket and said nothing; DockZ now shows the reason, and moving the
  data folder refuses such a location up front.
- Two copies of DockZ could run on the same data folder; the second one kept retrying a VM
  that could not start. A data-folder lock now lets only one copy run, and a VM that fails
  to start is reported instead of restarted (a VM that crashes while running is still
  restarted).
- Monitor no longer sits on "Measuring…" for up to a minute, and says it is reading stats
  instead of "No running containers" while they arrive.
- List filter chips no longer wrap mid-word when the header is crowded (seen on Machines);
  the search field shrinks instead.

## [0.2.1] - 2026-10-05

The first downloadable release: grab `DockZ-0.2.1.dmg` from the release assets.

### Added
- **Multiple environments** — manage other Docker engines from the same window: remote hosts
  over SSH or mutual TLS, or another engine's socket on this Mac (Colima, OrbStack, Docker
  Desktop). Every tab follows the environment picked in the sidebar (⌘1…⌘9); DockZ always
  opens on Local, and remote engines get an orange header and host-named confirmations.
  Windows engines are supported.
- **TLS keys in the Secure Enclave** — each TLS environment's client key is created inside the
  Mac's chip and used with Touch ID; only a signing request leaves the Mac. 90-day client
  certificates; the docker CLI reaches TLS engines through a private relay socket.
- **Setup guide in the app** for SSH, TLS and socket environments, failure hints, and the
  `DockZ env-guide` / `DockZ env-probe` commands.
- **Monitor tab** — live CPU, memory, network and disk per container, VM vitals, a storage
  breakdown, and cleanup of unused images, volumes and build cache.
- **Filters on every list** — scope chips with counts, multi-word search and sort; containers
  grouped by compose stack, crashes and unhealthy checks flagged. ⌘F / ⌘R / ⌘N.
- **Self-healing VM** — if the guest kernel fails or dockerd stops answering, DockZ restarts the
  VM by itself (crash-loop limited) and keeps the console logs of the last 5 boots.
- Portainer-style container detail page, advanced container settings as form fields,
  multi-network containers, launch at login.
- VM time zone setting (follows the Mac by default).
- Release DMG built by GitHub Actions, optionally Developer ID–signed and notarized;
  [signing guide](docs/deployment-guide.md) for running or re-signing it yourself.

### Changed
- Published ports bind to the address Docker reports, so the default `0.0.0.0` is reachable
  from the LAN.
- Docker engine settings (`daemon.json`) moved to **Settings → Advanced**.
- The app is signed with the hardened runtime; TLS uses Apple's swift-nio-ssl.
- The dashboard refreshes on Docker events instead of polling every 4 seconds.

### Fixed
- Crash in the Monitor disk breakdown when Docker reports `-1` for an unknown size.
- Snapshot name field squeezed by its form label.
- Release build on machines without an Apple Development certificate (CI runners): the
  signing-identity lookup ended the build script silently. Build scripts now report the
  failing line instead of exiting without a message.

## [0.2.0] - 2026-10-05

Tagged but not published: its release build failed (see 0.2.1). Everything it contained
ships in 0.2.1.

## [0.1.0] - 2026-07-16

Initial version, build from source only: the real `dockerd` in an Alpine VM on
Virtualization.framework, Docker Desktop–style dashboard, Multipass-style Linux machines with
k3s/k8s templates, automatic port forwarding, VM snapshots, Rosetta, Docker CLI on demand.

[Unreleased]: https://github.com/nextage-soft/dockz/compare/v0.4.0...HEAD
[0.4.0]: https://github.com/nextage-soft/dockz/releases/tag/v0.4.0
[0.3.1]: https://github.com/nextage-soft/dockz/releases/tag/v0.3.1
[0.3.0]: https://github.com/nextage-soft/dockz/releases/tag/v0.3.0
[0.2.6]: https://github.com/nextage-soft/dockz/releases/tag/v0.2.6
[0.2.5]: https://github.com/nextage-soft/dockz/releases/tag/v0.2.5
[0.2.4]: https://github.com/nextage-soft/dockz/releases/tag/v0.2.4
[0.2.3]: https://github.com/nextage-soft/dockz/releases/tag/v0.2.3
[0.2.2]: https://github.com/nextage-soft/dockz/releases/tag/v0.2.2
[0.2.1]: https://github.com/nextage-soft/dockz/releases/tag/v0.2.1
[0.2.0]: https://github.com/nextage-soft/dockz/tree/v0.2.0
[0.1.0]: https://github.com/nextage-soft/dockz/commit/3bed5ae
