defmodule BldgServer.Repo.Migrations.AddPrivateToBldgs do
  use Ecto.Migration

  def change do
    alter table(:bldgs) do
      add :private, :boolean, default: false, null: false
      add :private_credential_id, :bigint
    end

    # `BldgServer.Privacy` lists the private bldgs on every request: a handful of rows among tens of thousands
    create index(:bldgs, [:id], where: "private", name: :bldgs_private_index)
  end
end
