defmodule StarlightBot.BaseRepo.Migrations.TierList do
  use Ecto.Migration

  def up do
    execute ~S"""
    CREATE TABLE "tier_list_tiers" (
      "id" INTEGER PRIMARY KEY AUTOINCREMENT,
      "name" TEXT NOT NULL,
      "position" INTEGER NOT NULL
    )
    """

    execute ~S"""
    CREATE TABLE "tier_list_entries" (
      "profile_id" INTEGER PRIMARY KEY,
      "tier_id" INTEGER NOT NULL,
      "position" INTEGER NOT NULL
    )
    """

    execute ~S|CREATE INDEX "tier_list_entries_tier_id_position_index" ON "tier_list_entries" ("tier_id", "position")|

    execute ~S"""
    INSERT INTO "tier_list_tiers" ("name", "position") VALUES ('S', 0), ('A', 1), ('B', 2), ('C', 3), ('D', 4)
    """
  end

  def down, do: :ok
end
