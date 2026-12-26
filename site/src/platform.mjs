// Which Side A a visitor's device can run, from what the browser says about itself. A phone or tablet runs none of the
// downloads, though Android's user agent says Linux and an iPad's says Macintosh. No Mac has a touchscreen.

/** @typedef {'mac' | 'windows' | 'linux' | 'ios' | 'android'} Platform */

/**
 * @param {{ userAgent?: string, maxTouchPoints?: number, userAgentData?: { platform?: string, mobile?: boolean } }} navigator
 * @returns {Platform}
 */
export function visitorPlatform(navigator) {
  const hinted = navigator.userAgentData?.platform ?? '';
  const agent = navigator.userAgent ?? '';
  if (/iPhone|iPad|iPod/i.test(agent) || (/Macintosh/i.test(agent) && (navigator.maxTouchPoints ?? 0) > 1)) return 'ios';
  if (navigator.userAgentData?.mobile || hinted === 'Android' || /Android|Mobile/i.test(agent)) return 'android';
  if (hinted === 'Windows' || /Windows NT/i.test(agent)) return 'windows';
  if (hinted === 'Linux' || hinted === 'Chrome OS' || /Linux|X11|CrOS/i.test(agent)) return 'linux';
  return 'mac';
}

/** What the home page's buttons offer on a computer that isn't a Mac.
 * @type {Partial<Record<Platform, { label: string, href: string }>>} */
export const platformDownloads = {
  windows: { label: 'Get Side A for Windows', href: './windows/' },
  linux: { label: 'Get Side A for Linux', href: './linux/' },
};

/** On a phone or tablet the button sends the site's address to a computer instead.
 * @param {Platform} platform */
export const isHandheld = platform => platform === 'ios' || platform === 'android';
