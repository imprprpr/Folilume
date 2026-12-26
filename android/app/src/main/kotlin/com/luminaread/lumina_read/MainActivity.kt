package com.luminaread.lumina_read

import com.luminaread.lumina_read.engine.ArchiveExtractorPlugin
import com.luminaread.lumina_read.engine.SourceEnginePlugin
import com.luminaread.lumina_read.media.MediaSavePlugin
import com.luminaread.lumina_read.update.AppUpdatePlugin
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        SourceEnginePlugin.register(
            flutterEngine.dartExecutor.binaryMessenger,
            applicationContext,
        )
        ArchiveExtractorPlugin.register(
            flutterEngine.dartExecutor.binaryMessenger,
        )
        AppUpdatePlugin.register(
            flutterEngine.dartExecutor.binaryMessenger,
            applicationContext,
        )
        MediaSavePlugin.register(
            flutterEngine.dartExecutor.binaryMessenger,
            applicationContext,
        )
    }
}
