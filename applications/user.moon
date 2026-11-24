-- User management actions not related to modules

lapis = require "lapis"
db = require "lapis.db"

config = require("lapis.config").get!

import
  respond_to
  assert_error
  yield_error
  capture_errors_json
  from require "lapis.application"

import assert_valid, with_params from require "lapis.validate"

shapes = require "helpers.shapes"
types = require "lapis.validate.types"

password_shape = types.valid_text * types.string\length 2, 150

import
  ApiKeys
  Users
  Manifests
  ManifestModules
  Followings
  from require "models"

import
  assert_csrf
  require_login
  ensure_https
  capture_errors_404
  assert_editable
  verify_return_to
  capture_errors
  from require "helpers.app"

import
  transfer_endorsements
  from require "helpers.toolbox"

import load_module, load_manifest from require "helpers.loaders"
import paginated_modules, preload_latest_versions from require "helpers.modules"

import preload from require "lapis.db.model"

-- the GitHub button leaves the site, so return_to is carried in the state
-- GitHub sends back along with the csrf token
github_state = =>
  import encode_with_secret from require "lapis.util.encoding"
  encode_with_secret {
    csrf_token: @csrf_token
    return_to: verify_return_to(@params.return_to) or nil
  }

assert_table = (val) ->
  assert_error type(val) == "table", "malformed input, expecting table"
  val

validate_reset_token = =>
  if @params.token
    assert_valid @params, {
      { "id", is_integer: true }
    }

    @user = assert_error Users\find(@params.id), "invalid token"
    @user\get_data!
    assert_error @user.data.password_reset_token == @params.token, "invalid token"
    @token = @params.token
    true

class MoonRocksUser extends lapis.Application
  [user_profile: "/modules/:user"]: capture_errors_404 with_params {
    {"user", types.limited_text 256}
  }, (params) =>
    @user = assert_error Users\find(slug: params.user\lower!), "invalid user"
    if @user.slug != params.user
      return {
        status: 301
        redirect_to: @url_for @user
      }

    @title = "#{@user\name_for_display!}'s Modules"
    @user_following = @current_user and @current_user\find_follow @user

    paginated_modules @, @user, (mods) ->
      for mod in *mods
        mod.user = @user
      preload_latest_versions mods

    render: true

  [user_login: "/login"]: ensure_https respond_to {
    before: =>
      @canonical_url = @build_url @url_for "user_login"
      @title = "Login"
      @github_state = github_state @

    GET: =>
      render: true

    POST: capture_errors with_params {
      { "username", types.limited_text 80} -- this can also take an email
      { "password", types.valid_text * types.string\length 1, 150}
    }, (params) =>
      assert_csrf @

      user = assert_error Users\login params.username, params.password

      if user\has_totp!
        import encode_with_secret from require "lapis.util.encoding"
        import escape from require "lapis.util"
        token = encode_with_secret {
          id: user.id
          key: user\salt!
          expires: os.time! + 120
          return_to: verify_return_to(@params.return_to)
        }
        return redirect_to: @url_for("user_tfa_verify") .. "?token=" .. escape token

      user\write_session @, type: "login_password"

      redirect_to: verify_return_to(@params.return_to) or @url_for "index"
  }

  [user_tfa_verify: "/login/two-factor"]: ensure_https respond_to {
    before: =>
      @title = "Two-factor verification"

      if @current_user
        @write redirect_to: @url_for "index"
        return

      import decode_with_secret from require "lapis.util.encoding"

      message = @params.token and decode_with_secret(@params.token)

      unless message and message.id and message.expires and message.key
        @write redirect_to: @url_for "user_login"
        return

      if os.time! > message.expires
        @write redirect_to: @url_for "user_login"
        return

      @tfa_user = assert_error Users\find(message.id), "invalid token"

      unless @tfa_user\salt! == message.key
        @write redirect_to: @url_for "user_login"
        return

      @return_to = message.return_to

    GET: =>
      render: true

    POST: capture_errors with_params {
      { "code", types.valid_text * types.string\length 1, 16 }
    }, (params) =>
      assert_csrf @
      assert_error @tfa_user\verify_totp(params.code), "Invalid verification code"
      @tfa_user\write_session @, type: "login_password"
      redirect_to: verify_return_to(@return_to) or @url_for "index"
  }

  [user_register: "/register"]: ensure_https respond_to {
    before: =>
      @canonical_url = @build_url @url_for "user_register"
      @title = "Register Account"
      @github_state = github_state @

    GET: =>
      render: true

    POST: capture_errors with_params {
      { "username", types.limited_text 25 }
      { "password", password_shape }
      { "password_repeat", password_shape }
      { "email", types.limited_text(80) * shapes.email }
    }, (params) =>
      assert_csrf @
      assert_error params.password == params.password_repeat, "Password repeat does not match"

      if config.enable_turnstile
        {:cf_turnstile_response} = assert_valid @params, types.params_shape {
          {"cf-turnstile-response", types.valid_text, as: "cf_turnstile_response", error: "Please complete the human verification (missing param)"}
        }

        import verify_turnstile_response from require "helpers.turnstile"
        unless verify_turnstile_response cf_turnstile_response, require("helpers.remote_addr")!
          return yield_error "Please complete the human verification (invalid response)"

      {:username, :password, :email } = params
      user = assert_error Users\create username, password, email

      user\write_session @, type: "register"
      redirect_to: verify_return_to(@params.return_to) or @url_for"index"
  }

  -- TODO: make this post
  [user_logout: "/logout"]: =>
    @session.user = false

    if @current_user_session
      @current_user_session\revoke!

    redirect_to: "/"

  [user_forgot_password: "/user/forgot_password"]: ensure_https respond_to {
    GET: capture_errors =>
      validate_reset_token @
      render: true

    POST: capture_errors =>
      assert_csrf @

      if validate_reset_token @
        params = assert_valid @params, types.params_shape {
          {"password", password_shape}
          {"password_repeat", password_shape}
        }

        assert_error params.password == params.password_repeat, "Password repeat does not match"

        @user\update_password params.password, @
        @user.data\update { password_reset_token: db.NULL }
        redirect_to: @url_for"index"
      else
        params = assert_valid @params, types.params_shape {
          {"email", types.limited_text(80) * shapes.email / string.lower}
        }

        user = assert_error Users\find([db.raw "lower(email)"]: params.email),
          "don't know anyone with that email"

        token = user\generate_password_reset!

        reset_url = @build_url @url_for"user_forgot_password",
          query: "token=#{token}&id=#{user.id}"

        UserPasswordResetEmail = require "emails.user_password_reset"
        UserPasswordResetEmail\send @, user.email, { :user, :reset_url }

        redirect_to: @url_for"user_forgot_password" .. "?sent=true"
  }

  ["user_settings.link_github": "/settings/link-github"]: ensure_https require_login respond_to {
    GET: =>
      @user = @current_user
      @title = "Link GitHub - User Settings"
      @github_accounts = @user\get_github_accounts!
      render: true
  }

  ["user_settings.import_toolbox": "/settings/import-toolbox"]: ensure_https require_login respond_to {
    before: =>
      @user = @current_user

      import ToolboxImport from require "helpers.toolbox"
      import Modules from require "models"
      @to_import = ToolboxImport!\modules_endorsed_by_user @user

      if @to_import
        Modules\preload_relation @to_import, "user"
        Modules\preload_follows @to_import, @user
        @already_following = [m for m in *@to_import when m.current_user_following]
        @to_import = [m for m in *@to_import when not m.current_user_following]

    GET: =>
      @title = "Import Lua Toolbox - User Settings"
      render: true

    POST: =>
      assert_csrf @
      assert_error @to_import and next(@to_import), "missing modules to follow"

      for m in *@to_import
        @flow("followings")\follow_object m, "subscription"

      redirect_to: @url_for("user_settings.import_toolbox")
  }

  ["user_settings.reset_password": "/settings/reset-password"]: ensure_https require_login respond_to {
    before: =>
      @user = @current_user
      @title = "Reset Password - User Settings"

    GET: =>
      render: true

    POST: capture_errors with_params {
      {"password", types.params_shape {
        {"current_password", password_shape}
        {"new_password", password_shape}
        {"new_password_repeat", password_shape}
      }}
    }, (params) =>
      import UserActivityLogs from require "models"
      assert_csrf @
      passwords = params.password

      assert_error passwords.new_password == passwords.new_password_repeat,
        "Password repeat does not match"

      unless @user\check_password passwords.current_password
        UserActivityLogs\create_from_request @, {
          user_id: @user.id
          source: "web"
          action: "account.update_password_attempt"
          data: { reason: "incorrect old password" }
        }

        yield_error "Incorrect old password"
        error "Incorrect old password (not captured)"

      old_pword = @user.encrypted_password
      @user\update_password passwords.new_password, @

      UserActivityLogs\create_from_request @, {
        user_id: @user.id
        source: "web"
        action: "account.update_password"
        data: {
          encrypted_password: {
            before: old_pword
            after: @user.encrypted_password
          }
        }
      }

      redirect_to: @url_for "user_settings.reset_password", nil, reset_password: "true"
  }

  ["user_settings.two_factor_auth": "/settings/two-factor-auth"]: ensure_https require_login respond_to {
    before: =>
      @user = @current_user
      @title = "Two-Factor Authentication - User Settings"
      @has_totp = @user\has_totp!
      @requires_uploads = @user\requires_tfa_for_uploads!

    GET: =>
      @flash = @session.tfa_flash
      @session.tfa_flash = nil
      render: true

    POST: capture_errors with_params {
      { "current_password", password_shape }
      { "code", types.valid_text * types.string\length 1, 16 }
      { "action", types.one_of {"disable", "regenerate", "settings"} }
    }, (params) =>
      assert_csrf @
      assert_error @user\has_totp!, "Two-factor authentication is not enabled"
      assert_error @user\check_password(params.current_password), "Incorrect password"
      assert_error @user\verify_totp(params.code), "Invalid verification code"

      import UserActivityLogs from require "models"
      secret_row = assert_error @user\get_totp_secret!,
        "Two-factor authentication is not enabled"

      switch params.action
        when "disable"
          @user\disable_totp!
          UserActivityLogs\create_from_request @, {
            user_id: @user.id
            source: "web"
            action: "account.disable_two_factor"
          }
          redirect_to: @url_for "user_settings.two_factor_auth", nil, disabled: "true"

        when "regenerate"
          plaintext_codes = assert_error @user\enable_totp(secret_row.secret, {
            require_for_uploads: secret_row.require_for_uploads
          }), "Could not regenerate codes"
          @session.user_new_scratchcodes = plaintext_codes
          @session.user_new_scratchcodes_reason = "regenerated"
          redirect_to: @url_for "user_settings.tfa_scratchcodes"

        when "settings"
          settings_update = assert_valid @params, types.params_shape {
            {"require_for_uploads", types.empty / false + types.any / true}
          }

          was_required = secret_row.require_for_uploads
          secret_row\update settings_update

          if was_required != settings_update.require_for_uploads
            UserActivityLogs\create_from_request @, {
              user_id: @user.id
              source: "web"
              action: if settings_update.require_for_uploads
                "account.enable_tfa_for_uploads"
              else
                "account.disable_tfa_for_uploads"
            }

            @session.tfa_flash = if settings_update.require_for_uploads
              "Two-factor authentication is now required for API uploads."
            else
              "Two-factor authentication is no longer required for API uploads."
          else
            @session.tfa_flash = "Settings saved."

          redirect_to: @url_for "user_settings.two_factor_auth"
  }

  ["user_settings.tfa_setup": "/settings/two-factor-auth/setup"]: ensure_https require_login respond_to {
    before: =>
      @user = @current_user
      @title = "Set Up Two-Factor Authentication"
      if @user\has_totp!
        @write redirect_to: @url_for "user_settings.two_factor_auth"
        return

    GET: =>
      totp = require "helpers.totp"
      @secret = totp.generate_secret!
      @otpauth_url = totp.get_url @secret, @user.username
      render: true
  }

  ["user_settings.tfa_confirm": "/settings/two-factor-auth/confirm"]: ensure_https require_login respond_to {
    POST: capture_errors with_params {
      { "secret", types.valid_text * types.string\length 1, 64 }
      { "code", types.valid_text * types.string\length 1, 16 }
      { "current_password", password_shape }
    }, (params) =>
      assert_csrf @
      @user = @current_user

      assert_error not @user\has_totp!, "Two-factor authentication is already enabled"
      assert_error @user\check_password(params.current_password), "Incorrect password"

      totp = require "helpers.totp"
      assert_error totp.check_code(params.secret, params.code),
        "Invalid verification code — make sure your authenticator's clock is correct"

      plaintext_codes = assert_error @user\enable_totp(params.secret),
        "Could not enable two-factor authentication"

      import UserActivityLogs from require "models"
      UserActivityLogs\create_from_request @, {
        user_id: @user.id
        source: "web"
        action: "account.enable_two_factor"
      }

      @session.user_new_scratchcodes = plaintext_codes
      @session.user_new_scratchcodes_reason = "enrolled"
      redirect_to: @url_for "user_settings.tfa_scratchcodes"
  }

  ["user_settings.tfa_scratchcodes": "/settings/two-factor-auth/scratchcodes"]: ensure_https require_login respond_to {
    GET: =>
      @user = @current_user
      @title = "Backup Codes"
      @new_scratchcodes = @session.user_new_scratchcodes
      @new_scratchcodes_reason = @session.user_new_scratchcodes_reason
      @session.user_new_scratchcodes = nil
      @session.user_new_scratchcodes_reason = nil
      render: true
  }

  ["user_settings.api_keys": "/settings/api-keys"]: ensure_https require_login respond_to {
    before: =>
      @user = @current_user
      @title = "Api Keys - User Settings"
      @api_keys = if @params.revoked
        @show_revoked = true
        @user\get_revoked_api_keys!
      else
        @user\get_api_keys!

      import McpGrants from require "models"
      @mcp_grants = McpGrants\select "where user_id = ? and #{McpGrants.status_clauses.active} order by id desc", @user.id

    GET: =>
      render: true

    POST: capture_errors with_params {
      {"api_key", types.limited_text 512 }
      {"comment", types.empty / db.NULL + types.limited_text 255 }
    }, (params)=>
      assert_csrf @

      key = ApiKeys\find @current_user.id, assert params.api_key
      assert_error key and key.user_id == @current_user.id, "invalid key"
      assert_error not key.revoked, "invalid key"

      key\update {
        comment: params.comment
      }

      redirect_to: @url_for "user_settings.api_keys"
  }

  ["user_settings.revoke_mcp_grant": "/settings/mcp-grants/:id/revoke"]: ensure_https require_login respond_to {
    POST: capture_errors_json with_params {
      {"id", types.db_id}
    }, (params) =>
      assert_csrf @
      import McpGrants, UserActivityLogs from require "models"

      if grant = McpGrants\find user_id: @current_user.id, id: params.id
        grant\delete!

        UserActivityLogs\create_from_request @, {
          user_id: @current_user.id
          action: "account.revoke_mcp_grant"
          source: "web"
          data: {
            client_id: grant.client_id
            client_name: grant.client_name
          }
        }

      redirect_to: @url_for "user_settings.api_keys"
  }

  ["user_settings.profile": "/settings/profile"]: ensure_https require_login respond_to {
    before: =>
      @user = @current_user
      @title = "Profile - User Settings"

    GET: =>
      render: true

    POST: capture_errors with_params {
      {"profile", types.params_shape {
        {"website", shapes.url + types.empty / db.NULL}
        {"twitter", shapes.twitter_username + types.empty / db.NULL}
        {"github", types.limited_text(120) + types.empty / db.NULL}
        {"profile", types.limited_text(1024*4) + types.empty / db.NULL}
      }}
    }, (params) =>
      assert_csrf @
      profile_update = params.profile
      difference = shapes.difference profile_update, @user\get_data!

      if next difference
        @user\get_data!\update profile_update
        import UserActivityLogs from require "models"

        UserActivityLogs\create_from_request @, {
          user_id: @user.id
          source: "web"
          action: "account.update_profile"
          data: difference
        }

      redirect_to: @url_for "user_settings.profile"

  }

  ["user_settings.security_audit": "/settings/security-audit"]: ensure_https require_login respond_to {
    before: =>
      @user = @current_user
      @title = "Security Audit"

    GET: =>
      import UserServerLogs from require "models"
      @server_logs = UserServerLogs\select "where user_id = ? order by log_date asc", @current_user.id

      if @params.download
        ngx.header["Content-Type"] = "text/plain"
        for log in *@server_logs
          ngx.say log.log

        return skip_render: true

      render: true
  }

  ["user_settings.sessions": "/settings/sessions"]: ensure_https require_login respond_to {
    POST: capture_errors_json =>
      assert_csrf @
      assert_valid @params, {
        {"action", one_of: {"disable_session"}}
      }

      switch @params.action
        when "disable_session"
          assert_valid @params, {
            {"session_id", exists: true, is_integer: true}
          }

          import UserSessions from require "models"

          session = UserSessions\find {
            user_id: assert @current_user.id
            id: assert @params.session_id
          }

          if session
            session\revoke!

          return redirect_to: @url_for "user_settings.sessions"

    GET: =>
      import UserSessions from require "models"

      pager = UserSessions\paginated "
        where user_id = ?
        order by coalesce(last_active_at, created_at) desc
      ", @current_user.id, {
        per_page: 20
      }

      @sessions = pager\get_page!

      render: true
  }

  ["user_settings.activity": "/settings/activity"]: ensure_https require_login respond_to {
    GET: =>
      import UserActivityLogs from require "models"
      pager = UserActivityLogs\paginated "
        where user_id = ?
        order by created_at desc
      ", @current_user.id, {
        per_page: 40
        prepare_results: (logs) ->
          preload logs, "object", "user"
          logs
      }

      @user_activity_logs = pager\get_page!

      render: true
  }


  -- old settings url goes to api keys page since that's where tool points to
  "/settings": ensure_https require_login =>
    redirect_to: @url_for "user_settings.api_keys"

  [add_to_manifest: "/add-to-manifest/:user/:module"]: capture_errors_404 require_login respond_to {
    before: =>
      load_module @
      assert_editable @, @module

      @title = "Add Module To Manifest"

      already_in = { m.id, true for m in *@module\get_manifests! }
      @manifests = for m in *Manifests\select!
        continue if already_in[m.id]
        m

    GET: =>
      render: true

    POST: capture_errors =>
      assert_csrf @

      assert_valid @params, {
        { "manifest_id", is_integer: true }
      }

      manifest = assert_error Manifests\find(id: @params.manifest_id), "Invalid manifest id"

      unless manifest\allowed_to_add @current_user
        yield_error "Don't have permission to add to manifest"

      assert_error ManifestModules\create manifest, @module
      redirect_to: @url_for("module", @)
  }


  [remove_from_manifest: "/remove-from-manifest/:user/:module/:manifest"]: capture_errors_404 require_login respond_to {
    before: =>
      load_module @
      load_manifest @

      assert_editable @, @module

    GET: =>
      @title = "Remove Module From Manifest"

      assert_error ManifestModules\find({
        manifest_id: @manifest.id
        module_id: @module.id
      }), "Module is not in manifest"

      render: true

    POST: =>
      assert_csrf @

      ManifestModules\remove @manifest, @module
      redirect_to: @url_for("module", @)
  }


  [notifications: "/notifications"]: require_login =>
    import Notifications from require "models"
    @unseen_notifications = Notifications\select "
      where user_id = ? and not seen
      order by id desc
    ", @current_user.id

    @seen_notifications = Notifications\select "
      where user_id = ? and seen
      order by id desc
      limit 20
    ", @current_user.id

    if next(@unseen_notifications) and not @params.keep_notifications
      db.update Notifications\table_name!, {
        seen: true
      }, id: db.list [n.id for n in *@unseen_notifications]

    all = [n for n in *@unseen_notifications]
    for n in *@seen_notifications
      table.insert all, n

    Notifications\preload_for_display all
    @title = "Notifications"
    render: true

  [follow_user: "/users/:slug/follow"]: require_login capture_errors_404 =>
    followed_user = assert_error Users\find(slug: @params.slug),
      "Invalid User"

    assert_error @current_user.id != followed_user.id,
      "You can't follow yourself"

    @flow("followings")\follow_object followed_user, "subscription"

    redirect_to: @url_for followed_user

  [unfollow_user: "/users/:slug/unfollow"]: require_login capture_errors_404 =>
    unfollowed_user = assert_error Users\find(slug: @params.slug),
      "Invalid User"

    @flow("followings")\unfollow_object unfollowed_user, "subscription"

    redirect_to: @url_for unfollowed_user

  [weekly_digest: "/users/weekly_digest"]: require_login capture_errors_404 =>
    import Modules from require "models"

    weekly_favorites_followings_query = db.query "select object_id, count(*) from followings
      where object_type = 1 and created_at >= current_date - interval '7' day
      group by object_id order by count(*) desc limit 5"

    @weekly_favorites = {}

    for following in *weekly_favorites_followings_query
      table.insert @weekly_favorites, Modules\find following.object_id

    Users\include_in @weekly_favorites, "user_id"

--    render: true

    UserDigest = require "emails.user_digest"
    UserDigest\send @, @current_user.email, {
      current_user: @current_user,
      weekly_favorites: @weekly_favorites
    }
