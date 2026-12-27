import java.net.URI
import java.util.Properties

plugins {
    id("com.android.application")
}

// Settings that belong to one installation, not to the repository: the
// server's address, its private CA and the signing key. Each is read from
// the command line (-Pjoseph.url=...) and failing that from
// local.properties, which git ignores.
val local = Properties().apply {
    val file = rootProject.file("local.properties")
    if (file.isFile) file.inputStream().use { load(it) }
}

fun setting(name: String): String? =
    (providers.gradleProperty(name).orNull ?: local.getProperty(name))?.trim()?.ifEmpty { null }

val serverUrl = setting("joseph.url")
val serverCa = setting("joseph.ca")
val keystore = setting("joseph.keystore")

android {
    namespace = "io.github.garth.joseph"
    // Keep these two in step with platform and buildTools in ../shell.nix.
    // The libraries need the Android 17 platform to compile against. The
    // app still targets Android 16 (targetSdk below), so it keeps that
    // version's behaviour until Android 17's has been checked on a phone.
    compileSdk = 37
    buildToolsVersion = "37.0.0"

    defaultConfig {
        applicationId = "io.github.garth.joseph"
        // Android 14, the first with Health Connect built in.
        minSdk = 34
        targetSdk = 36
        // Android installs only a higher code over the app that is there: 6
        // is 0.4.0, 7 is 0.4.1 and 8 is 0.5.0.
        versionCode = 9
        // The page offers what an app can do only from the version that
        // does it. From 0.3.0 the app catches push-to-talk keys
        // (appCatchesKeys in assets/js/ptt.js). From 0.3.1 a press names
        // the key (appPress). From 0.4.0 the app lets the login page use
        // the camera for its QR scanner (login_scan.js). From 0.4.1 it
        // reads replies aloud (APP_SPEECH_SINCE in read_aloud.js) and can
        // be the phone's assistant (APP_ASSIST_SINCE in assist.js). From
        // 0.5.0 it shows a quick answer over the lock screen
        // (APP_QUICK_SINCE in assist.js). From 0.6.0 it plays the
        // server's voice (APP_PLAY_SINCE in server_voice.js).
        versionName = "0.6.0"

        buildConfigField("String", "SERVER_URL", "\"${serverUrl.orEmpty()}\"")
        // The name under the launcher icon and in Android's lists of apps.
        manifestPlaceholders["appLabel"] = "Joseph"
    }

    buildFeatures {
        buildConfig = true
    }

    signingConfigs {
        if (keystore != null) {
            create("release") {
                storeFile = file(keystore)
                storePassword = setting("joseph.keystore.password")
                keyAlias = setting("joseph.key.alias")
                keyPassword = setting("joseph.key.password")
            }
        }
    }

    buildTypes {
        debug {
            // A debug build is a different app to the phone, so it can sit
            // beside a release build and be removed without touching it.
            // joseph.debug.suffix gives it another ending, such as .dev, so
            // that a build for a development server can sit beside the
            // debug build for the server in use, with a login of its own.
            val suffix = setting("joseph.debug.suffix") ?: ".debug"
            applicationIdSuffix = suffix
            // Named after its ending ("Joseph debug", "Joseph dev"), so that
            // the copies on one phone can be told apart in the launcher and
            // in Android's choice of digital assistant.
            manifestPlaceholders["appLabel"] = "Joseph ${suffix.trimStart('.')}"
        }
        release {
            isMinifyEnabled = false
            // Without a key the release build comes out unsigned.
            signingConfig = signingConfigs.findByName("release")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

dependencies {
    implementation("androidx.activity:activity:1.13.0")
    implementation("androidx.core:core:1.19.1")
    implementation("androidx.webkit:webkit:1.18.0")
    // The websocket of the app's own connection to the server
    // (ConnectionService). It follows Android's trust settings, so the
    // server's CA applies to it as it does to the pages.
    implementation("com.squareup.okhttp3:okhttp:5.5.1")

    testImplementation("junit:junit:4.13.2")
    // Android's own org.json is not there in a unit test.
    testImplementation("org.json:json:20240303")
}

// Resources made from this installation's settings and from the web app's
// own files, so that neither is kept twice in the repository:
//
//   * xml/network_security_config.xml, which says whom the app trusts. For
//     the server's host that is the CA given in joseph.ca and no other, or
//     the system's CAs when none is given. An http address is allowed for
//     that host alone, which is how a development server is reached.
//   * raw/joseph_ca, the CA's certificate.
//   * drawable-nodpi/icon_art.png, the web app's icon, for the launcher.
abstract class ServerResources : DefaultTask() {
    @get:Input
    @get:Optional
    abstract val url: Property<String>

    @get:InputFile
    @get:Optional
    @get:PathSensitive(PathSensitivity.NONE)
    abstract val ca: RegularFileProperty

    @get:InputFile
    @get:PathSensitive(PathSensitivity.NONE)
    abstract val icon: RegularFileProperty

    @get:OutputDirectory
    abstract val output: DirectoryProperty

    @TaskAction
    fun generate() {
        val address = url.orNull ?: throw GradleException(
            "The app needs the server's address. Pass -Pjoseph.url=https://joseph.example " +
                "or put joseph.url in android/local.properties. See docs/android.md."
        )
        val uri = try {
            URI(address)
        } catch (error: Exception) {
            throw GradleException("joseph.url is not an address: $address")
        }
        val host = uri.host
        if (host == null || uri.scheme !in setOf("http", "https")) {
            throw GradleException("joseph.url has to be an http or https address with a host: $address")
        }
        val cleartext = uri.scheme == "http"
        val certificate = ca.orNull?.asFile
        if (certificate != null && cleartext) {
            throw GradleException("joseph.ca is for an https address, and joseph.url is $address")
        }

        val root = output.get().asFile
        root.deleteRecursively()

        val anchors = if (certificate != null) "@raw/joseph_ca" else "system"
        val config = """
            <?xml version="1.0" encoding="utf-8"?>
            <network-security-config>
                <base-config cleartextTrafficPermitted="false">
                    <trust-anchors>
                        <certificates src="system" />
                    </trust-anchors>
                </base-config>
                <domain-config cleartextTrafficPermitted="$cleartext">
                    <domain includeSubdomains="false">$host</domain>
                    <trust-anchors>
                        <certificates src="$anchors" />
                    </trust-anchors>
                </domain-config>
            </network-security-config>
        """.trimIndent() + "\n"

        root.resolve("xml").mkdirs()
        root.resolve("xml/network_security_config.xml").writeText(config)

        if (certificate != null) {
            val text = certificate.readText()
            if ("BEGIN CERTIFICATE" !in text) {
                throw GradleException("joseph.ca is not a PEM certificate: $certificate")
            }
            if ("PRIVATE KEY" in text) {
                throw GradleException("joseph.ca holds a private key. Give the certificate alone: $certificate")
            }
            root.resolve("raw").mkdirs()
            root.resolve("raw/joseph_ca").writeText(text)
        }

        root.resolve("drawable-nodpi").mkdirs()
        icon.get().asFile.copyTo(root.resolve("drawable-nodpi/icon_art.png"))
    }
}

val serverResources = tasks.register<ServerResources>("serverResources") {
    if (serverUrl != null) url.set(serverUrl)
    if (serverCa != null) ca.set(file(serverCa))
    icon.set(rootProject.file("../priv/static/icons/icon-512.png"))
}

androidComponents {
    onVariants { variant ->
        variant.sources.res?.addGeneratedSourceDirectory(serverResources, ServerResources::output)
    }
}
