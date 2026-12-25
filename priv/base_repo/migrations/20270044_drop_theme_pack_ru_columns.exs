defmodule StarlightBot.BaseRepo.Migrations.DropThemePackRuColumns do
  use Ecto.Migration

  def up do
    execute ~S|ALTER TABLE "theme_packs" DROP COLUMN "name_ru"|
    execute ~S|ALTER TABLE "theme_packs" DROP COLUMN "description_ru"|
  end

  def down, do: :ok
end
