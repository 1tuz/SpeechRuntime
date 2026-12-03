//! Turns stable per-speaker 10 ms probabilities into bounded incremental events.
//! Speaker labels and time offsets are relative to one diarization session.

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Turn {
    pub speaker: usize,
    pub start_ms: u64,
    pub end_ms: u64,
}

#[derive(Default)]
pub struct TurnTracker {
    active: Vec<Option<u64>>,
    next_ms: Option<u64>,
}

impl TurnTracker {
    pub fn new() -> Self { Self::default() }

    /// Contiguous frames only. Returns half-open turns, including a one-second
    /// partial interval for sustained speech so live clients are not blocked by
    /// a speaker who talks continuously. Overlap between speakers is retained.
    pub fn push(&mut self, start_ms: u64, probabilities: &[f32]) -> Result<Vec<Turn>, &'static str> {
        if probabilities.is_empty() || probabilities.len() > 8
            || probabilities.iter().any(|p| !p.is_finite() || !(0.0..=1.0).contains(p))
            || self.next_ms.is_some_and(|next| next != start_ms)
            || (!self.active.is_empty() && self.active.len() != probabilities.len()) {
            return Err("invalid diarization frame");
        }
        let end_ms = start_ms.checked_add(10).ok_or("invalid diarization timestamp")?;
        if self.active.is_empty() { self.active.resize(probabilities.len(), None); }
        let mut turns = Vec::new();
        for (speaker, (&probability, active)) in probabilities.iter().zip(self.active.iter_mut()).enumerate() {
            if probability >= 0.5 {
                let start = *active.get_or_insert(start_ms);
                if end_ms - start >= 1_000 {
                    turns.push(Turn { speaker, start_ms: start, end_ms });
                    *active = Some(end_ms);
                }
            } else if let Some(start) = active.take() {
                if start < start_ms { turns.push(Turn { speaker, start_ms: start, end_ms: start_ms }); }
            }
        }
        self.next_ms = Some(end_ms);
        Ok(turns)
    }

    pub fn finish(&mut self) -> Vec<Turn> {
        let end_ms = self.next_ms.unwrap_or(0);
        self.active.iter_mut().enumerate().filter_map(|(speaker, start)| {
            start.take().filter(|start_ms| *start_ms < end_ms)
                .map(|start_ms| Turn { speaker, start_ms, end_ms })
        }).collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn emits_distinct_overlapping_speakers_and_flushes() {
        let mut tracker = TurnTracker::new();
        assert!(tracker.push(0, &[0.8, 0.1]).unwrap().is_empty());
        assert!(tracker.push(10, &[0.8, 0.9]).unwrap().is_empty());
        let turns = tracker.push(20, &[0.1, 0.9]).unwrap();
        assert_eq!(turns, vec![Turn { speaker: 0, start_ms: 0, end_ms: 20 }]);
        assert_eq!(tracker.finish(), vec![Turn { speaker: 1, start_ms: 10, end_ms: 30 }]);
    }

    #[test]
    fn ongoing_speech_emits_bounded_intervals() {
        let mut tracker = TurnTracker::new();
        let mut output = Vec::new();
        for i in 0..250 { output.extend(tracker.push(i * 10, &[0.8]).unwrap()); }
        output.extend(tracker.finish());
        assert_eq!(output, vec![Turn { speaker: 0, start_ms: 0, end_ms: 1000 },
                                Turn { speaker: 0, start_ms: 1000, end_ms: 2000 },
                                Turn { speaker: 0, start_ms: 2000, end_ms: 2500 }]);
    }

    #[test]
    fn rejects_discontinuous_or_invalid_frames() {
        let mut tracker = TurnTracker::new();
        assert!(tracker.push(0, &[0.8]).is_ok());
        assert!(tracker.push(20, &[0.8]).is_err());
        assert!(tracker.push(10, &[f32::NAN]).is_err());
    }
}
