defmodule StarlightBot.BaseRepo.Migrations.ThemePackDanteId do
  use Ecto.Migration

  def up do
    execute ~S|ALTER TABLE "theme_packs" ADD COLUMN "dante_id" TEXT|
    execute ~S|CREATE UNIQUE INDEX "theme_packs_dante_id_index" ON "theme_packs" ("dante_id")|
  end

  def down, do: :ok
end
