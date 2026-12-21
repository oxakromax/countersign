package dev.slimes.countersign

import androidx.core.content.FileProvider

/**
 * Subclase propia para no chocar con otros FileProvider que traigan los plugins.
 * Solo expone `cache/updates/` (ver `res/xml/update_file_paths.xml`).
 */
class UpdateFileProvider : FileProvider()
