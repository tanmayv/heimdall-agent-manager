package contracts

// GitHub connection for delivery (forge sync). A user connects GitHub from
// Settings > Integrations: the hub's GitHub App is installed on their repos
// and its pull_request webhooks keep chain PRs in step. No timer polls GitHub.
//
//   GET    /api/v1/forge/github                     Forge_GitHub_Status_Wire
//   POST   /api/v1/forge/github/connect             Forge_GitHub_Connect_Wire (where to send the browser)
//   GET    /api/v1/forge/github/callback            GitHub's redirect after install/authorize (302 to Settings)
//   DELETE /api/v1/forge/github/installations/{id}  forget one linked installation
//   POST   /api/v1/forge/github/webhook             the GitHub App's webhook (X-Hub-Signature-256)
//   GET    /api/v1/forge/github/repositories        Forge_GitHub_Repositories_Wire: the repos the
//                                                    user's linked installations can see (needs the
//                                                    app's private key: can_list_repositories)

FORGE_GITHUB :: "github"
FORGE_GITHUB_CONNECT_STATE_TTL_MS :: 10 * 60 * 1000
// The Settings page the callback returns to; ?github= carries the outcome.
FORGE_GITHUB_SETTINGS_ROUTE :: "/#/settings/integrations"
FORGE_GITHUB_RESULT_CONNECTED :: "connected"
FORGE_GITHUB_RESULT_FAILED :: "failed"
FORGE_GITHUB_RESULT_NONE :: "none" // signed in, but no installation of this app is visible
FORGE_GITHUB_RESULT_SIGNIN :: "signin" // the browser that came back is not signed in to this hub

Forge_GitHub_Installation_Wire :: struct {
	installation_id:      i64 `json:"installation_id"`,
	account_login:        string `json:"account_login"`,
	account_type:         string `json:"account_type"`, // User | Organization
	repository_selection: string `json:"repository_selection"`, // all | selected
	// Where the user changes which repos the app sees, on GitHub.
	manage_url:           string `json:"manage_url"`,
	created_at:           i64 `json:"created_at"`,
	updated_at:           i64 `json:"updated_at"`,
}

Forge_GitHub_Status_Wire :: struct {
	// The hub has a GitHub App configured; without it Settings explains how.
	configured:    bool `json:"configured"`,
	app_slug:      string `json:"app_slug"`,
	installations: []Forge_GitHub_Installation_Wire `json:"installations"`,
	// The hub has the app's private key, so it can list repositories.
	can_list_repositories: bool `json:"can_list_repositories"`,
}

// Most repositories listed per installation (10 pages of 100).
FORGE_GITHUB_REPOS_MAX_PER_INSTALLATION :: 1000

Forge_GitHub_Repository_Wire :: struct {
	installation_id: i64 `json:"installation_id"`,
	full_name:       string `json:"full_name"`, // owner/name
	name:            string `json:"name"`,
	owner_login:     string `json:"owner_login"`,
	owner_type:      string `json:"owner_type"`, // User | Organization
	private:         bool `json:"private"`,
	default_branch:  string `json:"default_branch"`,
	clone_url:       string `json:"clone_url"`, // https
	html_url:        string `json:"html_url"`,
	pushed_at:       string `json:"pushed_at"`, // RFC 3339, "" if never
}

Forge_GitHub_Repositories_Wire :: struct {
	repositories: []Forge_GitHub_Repository_Wire `json:"repositories"`,
	// An installation's list could not be read (GitHub unreachable, app
	// uninstalled): the others are still listed.
	partial: bool `json:"partial"`,
}

Forge_GitHub_Connect_Wire :: struct {
	url: string `json:"url"`,
}
