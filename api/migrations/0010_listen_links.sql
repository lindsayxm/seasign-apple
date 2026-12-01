CREATE TABLE `sync_listen_links` (
	`user_id` text NOT NULL,
	`id` text NOT NULL,
	`updated_at` integer NOT NULL,
	`deleted_at` integer,
	`revision` integer NOT NULL,
	`changed_at` integer NOT NULL,
	`kind` text,
	`canonical` text,
	`opens_in` text,
	`name` text,
	`created_at` integer,
	PRIMARY KEY(`user_id`, `id`),
	FOREIGN KEY (`user_id`) REFERENCES `user`(`id`) ON UPDATE no action ON DELETE cascade
);
--> statement-breakpoint
CREATE INDEX `sync_listen_links_revision` ON `sync_listen_links` (`user_id`,`revision`);--> statement-breakpoint
ALTER TABLE `sync_state` ADD `listen_links_floor` integer DEFAULT 0 NOT NULL;