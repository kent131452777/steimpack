///|
#export_name("migrateRecord")
pub fn migrate_record(data : Bytes) -> Bytes {
  let record = @mseed.parse(data) catch { e => fail(Show::to_string(e)) }
  @wave.migrate_record(record) catch {
    e => fail(Show::to_string(e))
  }
}
