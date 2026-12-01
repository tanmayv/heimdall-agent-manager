-- The card retention policy pages settled cards by (updated_at, card_id) inside
-- a ~50 ms transaction. Only settled rows are indexed, so live cards pay nothing.
CREATE INDEX IF NOT EXISTS idx_cards_settled ON cards(updated_at, card_id)
  WHERE status IN ('accepted', 'rejected', 'discarded', 'resolved');
