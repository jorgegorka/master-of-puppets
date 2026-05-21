class AddCliColumnsToProviderConfigs < ActiveRecord::Migration[8.1]
  def change
    add_column :provider_configs, :permission_mode, :string
    add_column :provider_configs, :allowed_tools, :json, default: []
  end
end
