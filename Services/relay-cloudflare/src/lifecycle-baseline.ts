const key = "relay-lifecycle-baseline/v1";

export async function lifecycleBaselineComplete(control: R2Bucket, origin: string) {
  const record = await control.get(key);
  return !!record && record.size <= 512 && await record.text() === JSON.stringify({ version: 1, origin });
}

export async function markLifecycleBaselineComplete(control: R2Bucket, origin: string) {
  await control.put(key, JSON.stringify({ version: 1, origin }), { onlyIf: { etagDoesNotMatch: "*" } });
  if (!await lifecycleBaselineComplete(control, origin)) throw new Error("relay_lifecycle_baseline_unavailable");
}
