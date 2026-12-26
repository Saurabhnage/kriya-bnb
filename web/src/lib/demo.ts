/**
 * Demo controls (scenario overrides, the guardrail test, and running the public demo mandate without a
 * wallet) exist only when NEXT_PUBLIC_DEMO_MODE=on. Any other value leaves them off, and BNB Chain mainnet
 * refuses to start with them on: they let anyone change the risk scores every mandate shares.
 */
export function resolveDemoMode(flag: string | undefined, chainId: number): boolean {
  const on = flag?.trim().toLowerCase() === "on";
  if (on && chainId === 56) throw new Error("NEXT_PUBLIC_DEMO_MODE must not be on for BNB Chain mainnet (chain 56)");
  return on;
}
