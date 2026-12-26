import { bindings, defineConfig, triggers } from "cf/config";

// One Worker script, two sites. deploy.sh deploys both so they never drift:
//   default          fuckwisprflow.com, files from ../website
//   --mode macwispr  macwispr.lintlabs.org and .lintware.com, ../website-macwispr
const sites = {
	fuckwisprflow: {
		name: "fuckwisprflow-site",
		routes: [
			{ pattern: "fuckwisprflow.com/*", zone: "fuckwisprflow.com" },
			{ pattern: "www.fuckwisprflow.com/*", zone: "fuckwisprflow.com" },
		],
	},
	macwispr: {
		name: "macwispr-site",
		routes: [
			{ pattern: "macwispr.lintlabs.org/*", zone: "lintlabs.org" },
			{ pattern: "macwispr.lintware.com/*", zone: "lintware.com" },
		],
	},
};

export default defineConfig(({ mode }) => {
	const site = mode === "macwispr" ? sites.macwispr : sites.fuckwisprflow;
	return {
		accountId: "7efeb52ec5727a903edd8ef7ae8eb925",
		worker: {
			name: site.name,
			compatibilityDate: "2026-12-01",
			entrypoint: "src/index.js",
			workersDev: true,
			triggers: site.routes.map((route) => triggers.fetch(route)),
			assets: {
				// Unknown paths show the home page, as on Pages.
				notFoundHandling: "single-page-application",
				runWorkerFirst: ["/download/*"],
			},
			env: {
				DOWNLOADS: bindings.r2({ name: "macwispr-downloads" }),
				ASSETS: bindings.assets(),
			},
		},
	};
});
