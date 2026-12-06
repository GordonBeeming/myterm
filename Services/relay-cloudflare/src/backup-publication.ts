import { accountDeletion, commitAccountDeletion, queueActiveDeletion } from "./account-suppression";
import { backupHour } from "./backup-archive";

const key = "relay-backup-publication/v1";
const uuid = /^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/;
const maxHours = 29 * 24;
const maxControlBytes = 128 * 1024;
const maxContentionAttempts = 4;

export type PublishedBackup = { hour: number; id: string; expiresAt: number };
type PendingDeletion = { accountId: string; timestamp: number };
type PublicationControl = {
  version: 1;
  generation: string;
  revision: string;
  pendingDeletion: PendingDeletion | null;
  restoreAcceptance?: string;
  lastDeletion?: PendingDeletion & { predecessor: string };
  published: PublishedBackup[];
};

function unavailable(): never {
  throw new Error("relay_backup_publication_unavailable");
}

function validEntry(entry: PublishedBackup): boolean {
  return !!entry && Number.isSafeInteger(entry.hour) && entry.hour >= 0 && entry.hour % backupHour === 0 &&
    Number.isSafeInteger(entry.expiresAt) && entry.expiresAt > entry.hour &&
    entry.expiresAt - entry.hour <= maxHours * backupHour && typeof entry.id === "string" && uuid.test(entry.id);
}

async function publicationControl(control: R2Bucket) {
  const object = await control.get(key);
  if (!object || object.size > maxControlBytes) unavailable();
  const value = await object.json<PublicationControl>();
  if (!value || value.version !== 1 || typeof value.generation !== "string" || !uuid.test(value.generation) ||
      typeof value.revision !== "string" || !uuid.test(value.revision) ||
      (value.restoreAcceptance !== undefined && (typeof value.restoreAcceptance !== "string" ||
        !/^[0-9a-f]{64}$/.test(value.restoreAcceptance) || value.pendingDeletion !== null)) ||
      (value.pendingDeletion !== null && (!value.pendingDeletion || typeof value.pendingDeletion.accountId !== "string" ||
        !uuid.test(value.pendingDeletion.accountId) || !Number.isSafeInteger(value.pendingDeletion.timestamp) ||
        value.pendingDeletion.timestamp <= 0)) || !Array.isArray(value.published) || value.published.length > maxHours ||
      (value.lastDeletion !== undefined && (!value.lastDeletion || typeof value.lastDeletion.accountId !== "string" ||
        !uuid.test(value.lastDeletion.accountId) || typeof value.lastDeletion.predecessor !== "string" ||
        !uuid.test(value.lastDeletion.predecessor) || !Number.isSafeInteger(value.lastDeletion.timestamp))) ||
      !value.published.every((entry, index, all) => validEntry(entry) && (index === 0 || entry.hour > all[index - 1]!.hour))) {
    unavailable();
  }
  return { value, etag: object.etag };
}

// An authenticated setup operation provisions this marker in the non-restored bucket.
// Scheduled work and restore never initialize absent evidence.
export async function initializeBackupPublication(control: R2Bucket) {
  const initial: PublicationControl = {
    version: 1, generation: crypto.randomUUID(), revision: crypto.randomUUID(), pendingDeletion: null, published: [],
  };
  await control.put(key, JSON.stringify(initial), { onlyIf: { etagDoesNotMatch: "*" } });
  return (await publicationControl(control)).value.generation;
}

async function replaceControl(control: R2Bucket, etag: string, next: PublicationControl) {
  const value = JSON.stringify({ ...next, revision: crypto.randomUUID() });
  if (value.length > maxControlBytes) unavailable();
  return !!await control.put(key, value, { onlyIf: { etagMatches: etag } });
}

export async function backupPublicationGeneration(control: R2Bucket): Promise<string> {
  const { value } = await publicationControl(control);
  if (value.pendingDeletion) unavailable();
  return value.generation;
}

export async function publishedBackup(control: R2Bucket, hour: number, now: number): Promise<PublishedBackup | null> {
  const { value } = await publicationControl(control);
  if (value.pendingDeletion) unavailable();
  return value.published.find(entry => entry.hour === hour && now < entry.expiresAt) ?? null;
}

// A single CAS in the non-restored bucket makes an already-written candidate discoverable.
// Starting a deletion uses the same CAS, so either it wins or the export was already published.
export async function acceptBackupPublication(control: R2Bucket, generation: string, entry: PublishedBackup, now: number) {
  if (!validEntry(entry) || !Number.isSafeInteger(now) || now < entry.hour || now >= entry.hour + backupHour) return false;
  for (let index = 0; index < maxContentionAttempts; index++) {
    const { value, etag } = await publicationControl(control);
    const existing = value.published.find(published => published.hour === entry.hour);
    if (existing) return existing.id === entry.id && existing.expiresAt === entry.expiresAt;
    if (value.pendingDeletion || value.restoreAcceptance || value.generation !== generation) return false;
    const published = value.published.filter(existing => now < existing.expiresAt);
    published.push(entry);
    published.sort((left, right) => left.hour - right.hour);
    if (published.length > maxHours) unavailable();
    if (await replaceControl(control, etag, { ...value, published })) return true;
  }
  return false;
}

async function finishDeletion(control: R2Bucket, pending: PendingDeletion): Promise<number> {
  const committed = await commitAccountDeletion(control, pending.accountId, pending.timestamp);
  await queueActiveDeletion(control, pending.accountId, committed);
  for (let index = 0; index < maxContentionAttempts; index++) {
    const { value, etag } = await publicationControl(control);
    if (!value.pendingDeletion || value.pendingDeletion.accountId !== pending.accountId ||
        value.pendingDeletion.timestamp !== pending.timestamp) return committed;
    if (await replaceControl(control, etag, { ...value, pendingDeletion: null })) return committed;
  }
  return unavailable();
}

export async function recoverPendingBackupDeletion(control: R2Bucket) {
  const { value } = await publicationControl(control);
  if (value.pendingDeletion) await finishDeletion(control, value.pendingDeletion);
}

export async function holdRestoreAcceptance(control: R2Bucket, restoreGeneration: string, evidence: string, hour: number, now: number) {
  for (let attempt = 0; attempt < maxContentionAttempts; attempt++) {
    const { value, etag } = await publicationControl(control);
    if (value.pendingDeletion || value.generation !== evidence ||
        !value.published.some(entry => entry.hour === hour && now < entry.expiresAt)) return false;
    if (value.restoreAcceptance) return value.restoreAcceptance === restoreGeneration;
    if (await replaceControl(control, etag, { ...value, restoreAcceptance: restoreGeneration })) return true;
  }
  return false;
}

export async function releaseRestoreAcceptance(control: R2Bucket, restoreGeneration: string) {
  for (let attempt = 0; attempt < maxContentionAttempts; attempt++) {
    const { value, etag } = await publicationControl(control);
    if (value.restoreAcceptance !== restoreGeneration) return;
    const { restoreAcceptance: _, ...unlocked } = value;
    if (await replaceControl(control, etag, unlocked)) return;
  }
  unavailable();
}

export async function writeAccountDeletionForBackup(control: R2Bucket, accountId: string, timestamp: number): Promise<number> {
  if (!uuid.test(accountId) || !Number.isSafeInteger(timestamp) || timestamp <= 0) unavailable();
  for (let index = 0; index < maxContentionAttempts; index++) {
    const { value, etag } = await publicationControl(control);
    if (value.restoreAcceptance) unavailable();
    if (value.pendingDeletion) {
      if (value.pendingDeletion.accountId !== accountId) return unavailable();
      return finishDeletion(control, value.pendingDeletion);
    }
    const alreadyCommitted = await accountDeletion(control, accountId);
    if (alreadyCommitted !== null) return alreadyCommitted;
    const pendingDeletion = { accountId, timestamp };
    if (await replaceControl(control, etag, { ...value, generation: crypto.randomUUID(), pendingDeletion,
      lastDeletion: { ...pendingDeletion, predecessor: value.generation } })) {
      return finishDeletion(control, pendingDeletion);
    }
  }
  return unavailable();
}

export async function soleInterveningDeletion(control: R2Bucket, predecessor: string, accountId: string) {
  const { value } = await publicationControl(control);
  return !value.pendingDeletion && value.lastDeletion?.predecessor === predecessor &&
    value.lastDeletion.accountId === accountId ? value.generation : null;
}
