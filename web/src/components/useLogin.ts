"use client";

import { useCallback } from "react";
import { getAddress } from "viem";
import { createSiweMessage } from "viem/siwe";
import { useAccount, useSignMessage } from "wagmi";
import { api } from "@/lib/client";
import { CHAIN_ID } from "@/lib/config";

/**
 * Proves to the server that this browser controls the connected wallet: one free signature, then a 24-hour
 * cookie. Does nothing when no wallet is connected (read-only viewers) or it is already logged in.
 */
export function useLogin() {
  const { address: connected } = useAccount();
  const { signMessageAsync } = useSignMessage();

  return useCallback(async () => {
    if (!connected) return;
    const address = getAddress(connected);
    const session = await api<{ address: string | null }>("/api/auth");
    if (session.address === address) return;
    const { nonce } = await api<{ nonce: string }>("/api/auth?nonce=1");
    const message = createSiweMessage({
      address,
      chainId: CHAIN_ID,
      domain: window.location.host,
      uri: window.location.origin,
      nonce,
      version: "1",
      statement: "Log in to KRIYA. This is free and does not move any funds.",
      issuedAt: new Date(),
    });
    const signature = await signMessageAsync({ message });
    await api("/api/auth", { message, signature });
  }, [connected, signMessageAsync]);
}
