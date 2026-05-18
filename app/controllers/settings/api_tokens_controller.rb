class Settings::ApiTokensController < ApplicationController
  before_action :require_admin

  def index
    @api_tokens = Current.user.api_tokens.recent
  end

  def new
    @api_token = Current.user.api_tokens.build
  end

  def create
    name = params.dig(:api_token, :name).to_s.strip
    if name.blank?
      @api_token = Current.user.api_tokens.build(name: name)
      @api_token.errors.add(:name, "can't be blank")
      return render :new, status: :unprocessable_entity
    end

    _record, raw_token = ApiToken.create_with_secret!(user: Current.user, name: name)
    flash[:revealed_token] = raw_token
    redirect_to settings_api_tokens_path,
                notice: "Token created. Copy it now — it won't be shown again."
  rescue ActiveRecord::RecordInvalid => e
    @api_token = e.record
    render :new, status: :unprocessable_entity
  end

  def destroy
    token = Current.user.api_tokens.find(params[:id])
    token.destroy
    redirect_to settings_api_tokens_path, notice: "Token revoked."
  end
end
