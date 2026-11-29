package com.nimbox.tools.versioning;

import java.io.File;

import org.gradle.api.provider.Provider;
import org.gradle.api.provider.ProviderFactory;

public class VersionProvider {

    /**
     * The version a build carries: the one named with {@code -Pversion}, and
     * what git describes when none is named. Naming one is how a second build
     * of the same tree gets a version of its own.
     */
    public static Provider<String> create(ProviderFactory providers, File rootDir) {

        return providers.gradleProperty("version").orElse(describe(providers, rootDir));

    }

    private static Provider<String> describe(ProviderFactory providers, File rootDir) {

        return providers
                .exec(spec -> {
                    spec.setWorkingDir(rootDir);
                    spec.commandLine(
                            "git",
                            "describe",
                            "--tags",
                            "--match", "v*",
                            "--always",
                            "--dirty",
                            "--first-parent");
                })
                .getStandardOutput()
                .getAsText()
                .map(raw -> {
                    String trimmed = raw.trim();
                    if (trimmed.startsWith("v")) {
                        trimmed = trimmed.substring(1);
                    }

                    if (trimmed.isEmpty()) {
                        return "0.0.0";
                    }

                    var parts = trimmed.split("-", 2);

                    if (parts[0].matches("^\\d+\\.\\d+\\.\\d+$")) {
                        return trimmed;
                    } else {
                        return "0.0.0-" + trimmed;
                    }
                });

    }

}
