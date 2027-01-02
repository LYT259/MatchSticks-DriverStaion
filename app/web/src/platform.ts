import { isReferenceMode } from "./reference";

export type HostOS = "macos" | "windows" | "linux";

export interface PlatformEnv {
  platform?: string;
  userAgent?: string;
  userAgentDataPlatform?: string;
  referenceMode?: boolean;
}

/** Detects the current desktop host OS from browser/WebView navigator metadata.
 *  Always reports macOS in reference-capture mode (for 1:1 SwiftUI parity) or when no platform hint is present. */
export function detectHostOS(env?: PlatformEnv): HostOS {
  const inReference = env?.referenceMode ?? isReferenceMode();
  if (inReference) return "macos";

  const hasExplicitEnv = env !== undefined && (
    env.userAgentDataPlatform !== undefined
    || env.platform !== undefined
    || env.userAgent !== undefined
  );
  const nav = typeof navigator !== "undefined"
    ? (navigator as Navigator & { userAgentData?: { platform?: string } })
    : undefined;

  const uaDataPlatform = hasExplicitEnv ? (env?.userAgentDataPlatform ?? "") : (nav?.userAgentData?.platform ?? "");
  const platform = hasExplicitEnv ? (env?.platform ?? "") : (nav?.platform ?? "");
  const userAgent = hasExplicitEnv ? (env?.userAgent ?? "") : (nav?.userAgent ?? "");
  const probe = `${uaDataPlatform} ${platform} ${userAgent}`.trim();

  if (!probe) return "macos";
  if (/\b(windows|win32|win64|wince)\b/i.test(probe)) return "windows";
  if (/\b(linux|x11|ubuntu|debian|fedora|arch|cros)\b/i.test(probe) && !/\b(mac|macos|macintel|macppc|mac68k|macarm64|macintosh|darwin)\b/i.test(probe)) {
    return "linux";
  }
  if (/\b(mac|macos|macintel|macppc|mac68k|macarm64|macintosh|darwin)\b/i.test(probe)) return "macos";
  return "macos";
}

export function isMacOS(env?: PlatformEnv): boolean {
  return detectHostOS(env) === "macos";
}
