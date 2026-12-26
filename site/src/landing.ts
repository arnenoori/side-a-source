// The Linux and Windows pages ask GitHub for the sidead release and do nothing else with the network.
import './style.css';
import './doc.css';
import './landing.css';
import { fetchReleases, latestSideadRelease } from './release.mjs';

const status = document.getElementById('release-status');
const packages = document.getElementById('packages');
const copy = document.getElementById('copy-command');
const command = document.getElementById('install-command');
const setLink = (name: string, href: string) => {
  const anchor = document.querySelector<HTMLAnchorElement>(`[data-package="${name}"]`);
  if (anchor) anchor.href = href;
};

async function load() {
  try {
    const release = latestSideadRelease(await fetchReleases());
    if (!release) return;
    for (const arch of ['amd64', 'arm64']) {
      const files = release.packages[arch];
      if (!files) continue;
      setLink(`${arch}-tarball`, files.tarball);
      setLink(`${arch}-deb`, files.deb);
    }
    setLink('checksums', release.checksums);
    if (packages) packages.hidden = false;
    // Replacing a link someone is on would drop their keyboard focus, so then it waits until they leave it.
    const showVersion = () => { if (status && !status.contains(document.activeElement)) status.textContent = `Version ${release.version}`; };
    showVersion();
    status?.addEventListener('focusout', showVersion);
  } catch { /* The page already links to the downloads. */ }
}
void load();

async function copyCommand() {
  if (!copy) return;
  try {
    await navigator.clipboard.writeText(command?.textContent ?? '');
    copy.textContent = 'Copied';
  } catch { copy.textContent = 'Select and copy'; }
  setTimeout(() => { copy.textContent = 'Copy'; }, 2000);
}
copy?.addEventListener('click', () => { void copyCommand(); });
