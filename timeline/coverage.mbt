///|
priv struct Candidate {
  start_minute : Int64
  end_ns : @bigint.BigInt
}

///|
priv struct Coverage {
  // Start minutes strictly increase and their exclusive ends strictly decrease.
  // The first candidate therefore gives the furthest end under the known leaps.
  candidates : Array[Candidate]
  leap_minutes : Array[Int64]
  mut last_rate : Double
}

///|
/// A candidate at a later start minute will gain at least as many seconds
/// from future leap labels as every earlier candidate. If it already reaches
/// an earlier candidate's end, that earlier candidate can be discarded.
fn prune_ends(candidates : Array[Candidate], from : Int32) -> Unit {
  let mut kept = from
  for i in from..<candidates.length() {
    let candidate = candidates[i]
    while kept > 0 && candidates[kept - 1].end_ns <= candidate.end_ns {
      kept -= 1
    }
    candidates[kept] = candidate
    kept += 1
  }
  candidates.truncate(kept)
}

///|
/// Return the number of known leap minutes before this start. A newly
/// observed label shifts every record starting in a later minute by one second.
fn Coverage::observe_start(self : Coverage, start : Stamp) -> Int64 {
  match self.leap_minutes.binary_search(start.minute) {
    Ok(index) => index.to_int64()
    Err(index) => {
      if start.second == 60 {
        self.leap_minutes.insert(index, start.minute)
        for i, candidate in self.candidates {
          if candidate.start_minute > start.minute {
            self.candidates[i] = {
              ..candidate,
              end_ns: candidate.end_ns + 1000000000N,
            }
          }
        }
        prune_ends(self.candidates, 0)
      }
      index.to_int64()
    }
  }
}

///|
fn Coverage::include_end(self : Coverage, candidate : Candidate) -> Unit {
  let ends = self.candidates
  let at = match
    ends.binary_search_by(old => {
      old.start_minute.compare(candidate.start_minute)
    }) {
    Ok(i) => {
      if ends[i].end_ns >= candidate.end_ns {
        return
      }
      ends[i] = candidate
      i
    }
    Err(i) => {
      if i < ends.length() && ends[i].end_ns >= candidate.end_ns {
        return
      }
      ends.insert(i, candidate)
      i
    }
  }
  prune_ends(ends, at)
}
