// Which phones asked to hear when their Mac goes quiet, and which had an alert that no all-clear has followed. Both tables are
// made when first needed.
export class QuietDevices {
  constructor(private sql: SqlStorage) {}

  asked(): Set<string> {
    this.sql.exec('CREATE TABLE IF NOT EXISTS quiet_devices(id TEXT PRIMARY KEY)');
    return new Set(this.sql.exec<{ id: string }>('SELECT id FROM quiet_devices').toArray().map(row => row.id));
  }

  wanted(): boolean {
    return this.asked().size > 0;
  }

  ask(id: string, quiet: boolean) {
    this.asked();
    this.sql.exec(quiet ? 'INSERT OR IGNORE INTO quiet_devices VALUES (?)' : 'DELETE FROM quiet_devices WHERE id = ?', id);
  }

  // The phone is unpaired: nothing of it stays.
  forget(id: string) {
    this.ask(id, false);
    if (this.told()) this.sql.exec('DELETE FROM quiet_told WHERE id = ?', id);
  }

  // Each phone told and when the outage it was told of began. Null until one has been: a relay from before this table marked
  // only the Mac's row.
  told(): Map<string, number> | null {
    const exists = this.sql.exec("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'quiet_told'").toArray().length > 0;
    return exists ? new Map(this.sql.exec<{ id: string; outage: number }>('SELECT id, outage FROM quiet_told').toArray().map(row => [row.id, row.outage])) : null;
  }

  private makeTold() {
    this.sql.exec('CREATE TABLE IF NOT EXISTS quiet_told(id TEXT PRIMARY KEY, outage INTEGER)');
  }

  tell(id: string, outage: number) {
    this.makeTold();
    this.sql.exec('INSERT OR REPLACE INTO quiet_told VALUES (?, ?)', id, outage);
  }

  // The phones whose alert to take down, once. An outage that a relay from before this table told of (`alerted`), at the first
  // deploy or after a rollback, names no phone: then it is everyone who asked.
  take(alerted: boolean): Set<string> {
    const told = this.told();
    if (!told?.size) return alerted ? this.asked() : new Set();
    this.sql.exec('DELETE FROM quiet_told');
    return new Set(told.keys());
  }
}
