import { bindings, defineConfig } from "cf/config";

export default defineConfig({
	accountId: "7efeb52ec5727a903edd8ef7ae8eb925",
	worker: {
		name: "fuckwisprflow-site",
		compatibilityDate: "2026-12-01",
		entrypoint: "src/index.js",
		workersDev: true,
		assets: {
			// Unknown paths show the home page, as on Pages.
			notFoundHandling: "single-page-application",
			runWorkerFirst: [
				"/download/*",
			],
		},
		env: {
			DOWNLOADS: bindings.r2({
				name: "macwispr-downloads",
			}),
			ASSETS: bindings.assets(),
		},
	},
});
