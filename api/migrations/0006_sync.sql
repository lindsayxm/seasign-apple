CREATE TABLE `sync_calendar_links` (
	`user_id` text NOT NULL,
	`id` text NOT NULL,
	`updated_at` integer NOT NULL,
	`deleted_at` integer,
	`revision` integer NOT NULL,
	`changed_at` integer NOT NULL,
	`name` text,
	`url_ciphertext` text,
	`created_at` integer,
	PRIMARY KEY(`user_id`, `id`),
	FOREIGN KEY (`user_id`) REFERENCES `user`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
CREATE INDEX `sync_calendar_links_revision` ON `sync_calendar_links` (`user_id`,`revision`);--> statement-breakpoint
CREATE TABLE `sync_list_items` (
	`user_id` text NOT NULL,
	`id` text NOT NULL,
	`updated_at` integer NOT NULL,
	`deleted_at` integer,
	`revision` integer NOT NULL,
	`changed_at` integer NOT NULL,
	`kind` text,
	`title` text,
	`is_done` integer,
	`created_at` integer,
	PRIMARY KEY(`user_id`, `id`),
	FOREIGN KEY (`user_id`) REFERENCES `user`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
CREATE INDEX `sync_list_items_revision` ON `sync_list_items` (`user_id`,`revision`);--> statement-breakpoint
CREATE TABLE `sync_saved_items` (
	`user_id` text NOT NULL,
	`id` text NOT NULL,
	`updated_at` integer NOT NULL,
	`deleted_at` integer,
	`revision` integer NOT NULL,
	`changed_at` integer NOT NULL,
	`link` text,
	`title` text,
	`source` text,
	`published` integer,
	`date_source` text,
	`excerpt` text,
	`category` text,
	`notes` text,
	`saved_at` integer,
	`origin` text,
	`interest` text,
	PRIMARY KEY(`user_id`, `id`),
	FOREIGN KEY (`user_id`) REFERENCES `user`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
CREATE INDEX `sync_saved_items_revision` ON `sync_saved_items` (`user_id`,`revision`);--> statement-breakpoint
CREATE TABLE `sync_settings` (
	`user_id` text NOT NULL,
	`key` text NOT NULL,
	`value` text NOT NULL,
	`updated_at` integer NOT NULL,
	`changed_at` integer NOT NULL,
	PRIMARY KEY(`user_id`, `key`),
	FOREIGN KEY (`user_id`) REFERENCES `user`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
CREATE TABLE `sync_sites` (
	`user_id` text NOT NULL,
	`id` text NOT NULL,
	`updated_at` integer NOT NULL,
	`deleted_at` integer,
	`revision` integer NOT NULL,
	`changed_at` integer NOT NULL,
	`url` text,
	`title` text,
	`category` text,
	`mode` text,
	`feed_url` text,
	`created_at` integer,
	PRIMARY KEY(`user_id`, `id`),
	FOREIGN KEY (`user_id`) REFERENCES `user`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
CREATE INDEX `sync_sites_revision` ON `sync_sites` (`user_id`,`revision`);--> statement-breakpoint
CREATE TABLE `sync_state` (
	`user_id` text PRIMARY KEY NOT NULL,
	`revision` integer DEFAULT 0 NOT NULL,
	`calendar_links_floor` integer DEFAULT 0 NOT NULL,
	`sites_floor` integer DEFAULT 0 NOT NULL,
	`saved_items_floor` integer DEFAULT 0 NOT NULL,
	`list_items_floor` integer DEFAULT 0 NOT NULL,
	FOREIGN KEY (`user_id`) REFERENCES `user`(`id`) ON UPDATE no action ON DELETE cascade
);
